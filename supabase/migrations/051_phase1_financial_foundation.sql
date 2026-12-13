-- ============================================================================
-- Migration 051: Phase 1 — Hardened Financial Foundation & Accounting Engine
-- ============================================================================
-- Pre-deployment verified: Migration 051 has NOT been applied to production.
-- Preserves all immutability triggers (trg_party_financial_ledger_immutable,
-- trg_payments_no_delete) and zero automatic historical mutation rules.
--
-- Corrections included:
--  P0-1: Hardened scoped protection triggers (no global trigger bypass / no UPDATE
--        on ledger) + Admin-only controlled deletion strictly limited to confirmed
--        test/erroneous records with no genuine financial effects (pending cheque,
--        pending_verification/rejected UPI, cancelled, bogus credit on open routes)
--        requiring confirmation + reason + audit log; genuine financial transactions
--        (settled cash, cleared cheques, verified UPI, reconciled routes) require
--        audited reversal via reverse_payment_with_ledger.
--  P0-2: Fixed SECURITY DEFINER authorization using auth.role() + auth.uid() +
--        verified profiles role helpers; separated internal accounting helpers;
--        validated worker/party/route scope on standalone worker payments.
--  P0-3: Strict UPI verification state machine:
--        pending_verification ('pending') -> verified ('cleared' + single ledger credit)
--        or rejected ('rejected' + reversal iff previously credited).
--        Added verify_upi_payment_with_ledger & reject_upi_payment_with_ledger.
--  P0-4: Standardized canonical lock ordering across all financial RPCs:
--        parties -> picklists -> invoices -> deliveries -> delivery_items -> payments
--  P0-5: Auth & scope check BEFORE idempotency lookup; idempotency payload hash
--        conflict rejection; transaction advisory locks for concurrent UTR/cheque/key safety.
--  P0-6: Cross-path overpayment guard covering prior admin/worker collections,
--        pending cheques, pending UPI verification, split payments & credit validation.
--  P0-7: Canonical invoice_payment_allocations table removing LIMIT 1 arbitrary selection,
--        supporting delivery_id NULL direct invoice payments & multi-delivery invoices.
--  P0-8: Incomplete historical ledger guard protecting pre-051 opening/historical balances.
--  P1-9: Canonical separated route & financial summary aggregates (planned, delivered,
--        cash, recorded/pending/verified online, pending/cleared cheques, explicit credit,
--        unclassified unpaid, prior recoveries, worker-held cash, admin office collections).
--  P1-10: Authoritative route party union & completed unique party counts (BOOL_AND).
--  P1-11: Strict unique delivery_item_id coverage, zero-item/zero-value delivery guards,
--         free qty included in check_route_stock & route check-in, UOM-aware COGS WAC.
--  P1-12: Closed/reconciled route mutation protection preserving historical snapshots.
-- ============================================================================

-- ── 1. Additive Schema, Constraints & Canonical Allocation Table ───────────────

ALTER TABLE public.parties
    ADD COLUMN IF NOT EXISTS opening_balance NUMERIC(12, 2) NOT NULL DEFAULT 0;

ALTER TABLE public.deliveries
    ADD COLUMN IF NOT EXISTS is_explicit_credit BOOLEAN NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS credit_marked_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS credit_marked_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL;

-- Fix baseline schema.sql gap: delivery_items carries set_updated_at trigger without updated_at column
ALTER TABLE public.delivery_items
    ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();

ALTER TABLE public.payments
    ADD COLUMN IF NOT EXISTS recorded_by_user_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS recorded_by_role TEXT,
    ADD COLUMN IF NOT EXISTS verification_status TEXT NOT NULL DEFAULT 'not_required',
    ADD COLUMN IF NOT EXISTS verified_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS verified_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS collection_scope TEXT NOT NULL DEFAULT 'unspecified',
    ADD COLUMN IF NOT EXISTS collected_picklist_id UUID REFERENCES public.picklists(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS collected_route_id UUID REFERENCES public.routes(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS payload_hash TEXT;

ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS payments_status_check;
ALTER TABLE public.payments ADD CONSTRAINT payments_status_check
    CHECK (status IN ('collected', 'pending', 'cleared', 'bounced', 'reversed', 'cancelled', 'rejected'));

ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS chk_payments_verification_status;
ALTER TABLE public.payments ADD CONSTRAINT chk_payments_verification_status
    CHECK (verification_status IN ('not_required', 'pending_verification', 'verified', 'rejected'));

ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS chk_payments_collection_scope;
ALTER TABLE public.payments ADD CONSTRAINT chk_payments_collection_scope
    CHECK (collection_scope IN ('current_delivery', 'prior_outstanding', 'advance', 'unspecified'));

CREATE INDEX IF NOT EXISTS idx_payments_upi_ref_norm
    ON public.payments (upper(trim(reference_number)))
    WHERE payment_mode = 'upi' AND reference_number IS NOT NULL AND trim(reference_number) <> '';

CREATE INDEX IF NOT EXISTS idx_payments_collected_picklist
    ON public.payments (collected_picklist_id)
    WHERE collected_picklist_id IS NOT NULL;

-- Conditionally create strict concurrency-safe unique indexes only if no historical duplicates exist
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM public.payments
        WHERE payment_mode = 'upi'
          AND reference_number IS NOT NULL
          AND trim(reference_number) <> ''
          AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
        GROUP BY upper(trim(reference_number))
        HAVING COUNT(*) > 1
    ) THEN
        CREATE UNIQUE INDEX IF NOT EXISTS idx_payments_upi_active_norm_uq
            ON public.payments (upper(trim(reference_number)))
            WHERE payment_mode = 'upi'
              AND reference_number IS NOT NULL
              AND trim(reference_number) <> ''
              AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected');
    ELSE
        RAISE NOTICE 'NOTICE: Pre-existing active duplicate UPI references found; run phase1_pre_migration_audit.sql before enabling idx_payments_upi_active_norm_uq.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.payments
        WHERE payment_mode = 'cheque'
          AND cheque_number IS NOT NULL
          AND trim(cheque_number) <> ''
          AND status IN ('pending', 'cleared')
        GROUP BY party_id, upper(trim(cheque_number))
        HAVING COUNT(*) > 1
    ) THEN
        CREATE UNIQUE INDEX IF NOT EXISTS idx_payments_cheque_active_norm_uq
            ON public.payments (party_id, upper(trim(cheque_number)))
            WHERE payment_mode = 'cheque'
              AND cheque_number IS NOT NULL
              AND trim(cheque_number) <> ''
              AND status IN ('pending', 'cleared');
    ELSE
        RAISE NOTICE 'NOTICE: Pre-existing active duplicate cheque numbers found; run phase1_pre_migration_audit.sql before enabling idx_payments_cheque_active_norm_uq.';
    END IF;
END $$;

ALTER TABLE public.party_financial_ledger DROP CONSTRAINT IF EXISTS party_financial_ledger_entry_type_check;
ALTER TABLE public.party_financial_ledger ADD CONSTRAINT party_financial_ledger_entry_type_check
    CHECK (entry_type IN ('opening_balance', 'sale', 'payment', 'payment_reversal', 'cheque_bounce', 'credit_adjustment'));

ALTER TABLE public.invoices DROP CONSTRAINT IF EXISTS invoices_status_check;
ALTER TABLE public.invoices ADD CONSTRAINT invoices_status_check
    CHECK (status IN ('pending', 'delivered', 'unpaid', 'paid', 'partial', 'refused', 'cancelled'));

-- Canonical Invoice Payment Allocations table (P0-7)
CREATE TABLE IF NOT EXISTS public.invoice_payment_allocations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    payment_id UUID NOT NULL REFERENCES public.payments(id) ON DELETE RESTRICT,
    invoice_id UUID NOT NULL REFERENCES public.invoices(id) ON DELETE RESTRICT,
    delivery_id UUID REFERENCES public.deliveries(id) ON DELETE SET NULL,
    allocated_amount NUMERIC(12, 2) NOT NULL CHECK (allocated_amount > 0),
    allocation_status TEXT NOT NULL CHECK (allocation_status IN ('active', 'pending', 'released')),
    allocation_kind TEXT NOT NULL DEFAULT 'delivery_linked'
        CHECK (allocation_kind IN ('delivery_linked', 'invoice_pro_rata', 'invoice_direct')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_ipa_payment_invoice_delivery
    ON public.invoice_payment_allocations (
        payment_id,
        invoice_id,
        COALESCE(delivery_id, '00000000-0000-0000-0000-000000000000'::uuid)
    );

CREATE INDEX IF NOT EXISTS idx_ipa_invoice_id ON public.invoice_payment_allocations(invoice_id);
CREATE INDEX IF NOT EXISTS idx_ipa_delivery_id ON public.invoice_payment_allocations(delivery_id);
CREATE INDEX IF NOT EXISTS idx_ipa_payment_id ON public.invoice_payment_allocations(payment_id);

ALTER TABLE public.invoice_payment_allocations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "ipa_horizontal_select" ON public.invoice_payment_allocations;
CREATE POLICY "ipa_horizontal_select"
    ON public.invoice_payment_allocations FOR SELECT
    TO authenticated
    USING (
        public.is_current_user_admin_or_master()
        OR (
            public.is_current_user_worker()
            AND EXISTS (
                SELECT 1
                FROM public.payments pay
                LEFT JOIN public.picklists pl ON pl.id = pay.picklist_id
                WHERE pay.id = invoice_payment_allocations.payment_id
                  AND (pay.worker_id = public.get_current_worker_id() OR pl.worker_id = public.get_current_worker_id())
            )
        )
    );

DROP POLICY IF EXISTS "ipa_deny_client_writes" ON public.invoice_payment_allocations;
CREATE POLICY "ipa_deny_client_writes"
    ON public.invoice_payment_allocations FOR ALL
    TO anon, authenticated
    USING (false)
    WITH CHECK (false);

REVOKE INSERT, UPDATE, DELETE ON public.invoice_payment_allocations FROM anon, authenticated, PUBLIC;
GRANT SELECT ON public.invoice_payment_allocations TO authenticated, service_role;
GRANT ALL ON public.invoice_payment_allocations TO service_role;

-- Hardened scoped protection triggers: removes 029's blanket global bypass
-- ('distrotrack.allow_admin_payment_delete' = 'on') and never allows UPDATE on
-- party_financial_ledger. Physical deletion is permitted ONLY inside a verified
-- Admin/Master single-payment deletion call bound to the exact payment UUID,
-- non-empty correction reason, and explicit confirmation flag.
CREATE OR REPLACE FUNCTION public.prevent_payment_deletion()
RETURNS TRIGGER AS $$
BEGIN
    IF (auth.role() = 'service_role' OR public.is_current_user_admin_or_master())
       AND current_setting('distrotrack.delete_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.delete_reason', true)), '') <> ''
       AND NULLIF(current_setting('distrotrack.delete_target_payment_id', true), '') = OLD.id::text THEN
        RETURN OLD;
    END IF;
    RAISE EXCEPTION 'Direct deletion of payments is prohibited. Use authorized payment reversal or confirmed Admin Delete on unsettled/erroneous records.';
END;
$$ LANGUAGE plpgsql;

ALTER FUNCTION public.prevent_payment_deletion() SET search_path = public, auth, pg_temp;

CREATE OR REPLACE FUNCTION public.prevent_financial_ledger_modification()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'DELETE'
       AND OLD.entry_type = 'payment'
       AND OLD.payment_id IS NOT NULL
       AND (auth.role() = 'service_role' OR public.is_current_user_admin_or_master())
       AND current_setting('distrotrack.delete_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.delete_reason', true)), '') <> ''
       AND NULLIF(current_setting('distrotrack.delete_target_payment_id', true), '') = OLD.payment_id::text THEN
        RETURN OLD;
    END IF;
    RAISE EXCEPTION 'party_financial_ledger is append-only. UPDATE and unauthorized DELETE operations are prohibited.';
END;
$$ LANGUAGE plpgsql;

ALTER FUNCTION public.prevent_financial_ledger_modification() SET search_path = public, auth, pg_temp;

-- Verify financial protection triggers are intact (never disabled or dropped)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgname = 'trg_party_financial_ledger_immutable'
          AND tgrelid = 'public.party_financial_ledger'::regclass
          AND tgenabled IN ('O', 'A')
    ) THEN
        RAISE EXCEPTION 'Security invariant violated: trg_party_financial_ledger_immutable missing or disabled.';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgname = 'trg_payments_no_delete'
          AND tgrelid = 'public.payments'::regclass
          AND tgenabled IN ('O', 'A')
    ) THEN
        RAISE EXCEPTION 'Security invariant violated: trg_payments_no_delete missing or disabled.';
    END IF;
END $$;

-- ── 2. Internal Ledger & Protection Helpers (Revoked from Clients) ─────────────

CREATE OR REPLACE FUNCTION public._compute_party_outstanding_internal(p_party_id UUID)
RETURNS NUMERIC
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT ROUND((
        CASE
            WHEN EXISTS (
                SELECT 1
                FROM public.party_financial_ledger l0
                WHERE l0.party_id = p_party_id
                  AND l0.entry_type = 'opening_balance'
                  AND l0.status = 'valid'
            ) THEN 0::numeric
            ELSE COALESCE((SELECT opening_balance FROM public.parties WHERE id = p_party_id), 0::numeric)
        END
        + COALESCE((
            SELECT SUM(CASE WHEN l.direction = 'debit' THEN l.amount ELSE -l.amount END)
            FROM public.party_financial_ledger l
            WHERE l.party_id = p_party_id
              AND l.status = 'valid'
        ), 0::numeric)
    ), 2)::numeric(12, 2);
$$;

REVOKE ALL ON FUNCTION public._compute_party_outstanding_internal(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._compute_party_outstanding_internal(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public._party_has_incomplete_ledger(p_party_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT (
        EXISTS (
            SELECT 1
            FROM public.deliveries d
            WHERE d.party_id = p_party_id
              AND d.status IN ('delivered', 'partial')
              AND COALESCE(d.delivered_amount, 0) > 0
              AND NOT EXISTS (
                  SELECT 1
                  FROM public.party_financial_ledger l
                  WHERE l.delivery_id = d.id
                    AND l.entry_type = 'sale'
                    AND l.status = 'valid'
              )
        )
        OR (
            COALESCE((SELECT opening_balance FROM public.parties WHERE id = p_party_id), 0) = 0
            AND COALESCE((SELECT outstanding_amount FROM public.parties WHERE id = p_party_id), 0) <> 0
            AND NOT EXISTS (
                SELECT 1
                FROM public.party_financial_ledger l
                WHERE l.party_id = p_party_id
                  AND l.status = 'valid'
            )
        )
    );
$$;

REVOKE ALL ON FUNCTION public._party_has_incomplete_ledger(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._party_has_incomplete_ledger(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public._apply_party_balance_update(
    p_party_id UUID,
    p_net_delta NUMERIC DEFAULT 0
)
RETURNS NUMERIC
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_party record;
    v_target numeric(12, 2);
BEGIN
    SELECT * INTO v_party
    FROM public.parties
    WHERE id = p_party_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Party % not found', p_party_id;
    END IF;

    IF public._party_has_incomplete_ledger(p_party_id) THEN
        -- Preserve unledgered pre-051 balance by applying exact incremental delta from this transaction
        v_target := ROUND(COALESCE(v_party.outstanding_amount, 0) + COALESCE(p_net_delta, 0), 2);
    ELSE
        v_target := public._compute_party_outstanding_internal(p_party_id);
    END IF;

    UPDATE public.parties
    SET outstanding_amount = v_target,
        updated_at = now()
    WHERE id = p_party_id;

    RETURN v_target;
END;
$$;

REVOKE ALL ON FUNCTION public._apply_party_balance_update(UUID, NUMERIC) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._apply_party_balance_update(UUID, NUMERIC) TO service_role;

-- ── 3. External RPC: get_party_outstanding (Strict Auth & Scope Check) ────────

CREATE OR REPLACE FUNCTION public.get_party_outstanding(p_party_id UUID)
RETURNS NUMERIC
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_current_worker uuid;
BEGIN
    IF auth.role() = 'service_role' THEN
        NULL;
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    ELSIF public.is_current_user_admin_or_master() THEN
        NULL;
    ELSIF public.is_current_user_worker() THEN
        v_current_worker := public.get_current_worker_id();
        IF v_current_worker IS NULL OR (
            NOT EXISTS (
                SELECT 1
                FROM public.picklist_parties pp
                JOIN public.picklists pl ON pl.id = pp.picklist_id
                WHERE pp.party_id = p_party_id AND pl.worker_id = v_current_worker
            )
            AND NOT EXISTS (
                SELECT 1
                FROM public.deliveries d
                WHERE d.party_id = p_party_id AND d.worker_id = v_current_worker
            )
            AND NOT EXISTS (
                SELECT 1
                FROM public.parties pt
                JOIN public.routes r ON r.id = pt.route_id
                WHERE pt.id = p_party_id AND r.assigned_worker_id = v_current_worker
            )
        ) THEN
            RAISE EXCEPTION 'Unauthorized: Party is outside assigned worker scope.' USING ERRCODE = '42501';
        END IF;
    ELSE
        RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
    END IF;

    IF public._party_has_incomplete_ledger(p_party_id) THEN
        RETURN COALESCE((SELECT outstanding_amount FROM public.parties WHERE id = p_party_id), 0::numeric(12, 2));
    END IF;

    RETURN public._compute_party_outstanding_internal(p_party_id);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.get_party_outstanding(UUID) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_party_outstanding(UUID) TO authenticated, service_role;

-- ── 4. Internal Canonical Financial Status Predicate & Allocation Engine ──────
-- Payment Status Policy:
--   Realized settled = cash('collected','cleared') + cheque('cleared')
--                    + upi(status IN ('cleared','collected') AND verification_status IN ('verified','not_required'))
--   Pending reservation = cheque('pending') + upi(status='pending' OR verification_status='pending_verification')
--   Never counted anywhere as realized or pending: credit, reversed, bounced, cancelled, rejected.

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
        WHEN p_mode = 'cash' AND p_status IN ('collected', 'cleared') THEN true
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
        WHEN p_mode = 'cheque' AND p_status = 'pending' THEN true
        WHEN p_mode = 'upi' AND p_status = 'pending' AND COALESCE(p_verif_status, 'pending_verification') = 'pending_verification' THEN true
        ELSE false
    END;
$$;

REVOKE ALL ON FUNCTION public._is_payment_realized(text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._is_payment_pending_settlement(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._is_payment_realized(text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public._is_payment_pending_settlement(text, text, text) TO service_role;

CREATE OR REPLACE FUNCTION public._allocate_payment_to_invoice(
    p_payment_id UUID,
    p_invoice_id UUID,
    p_delivery_id UUID,
    p_amount NUMERIC,
    p_alloc_status TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_del record;
    v_remaining numeric(12, 2) := p_amount;
    v_del_cap numeric(12, 2);
    v_del_used numeric(12, 2);
    v_slice numeric(12, 2);
    v_del_count integer := 0;
BEGIN
    IF p_invoice_id IS NULL OR p_amount IS NULL OR p_amount <= 0 THEN
        RETURN;
    END IF;

    IF p_delivery_id IS NOT NULL THEN
        INSERT INTO public.invoice_payment_allocations (
            payment_id, invoice_id, delivery_id, allocated_amount, allocation_status, allocation_kind
        ) VALUES (
            p_payment_id, p_invoice_id, p_delivery_id, ROUND(p_amount, 2), p_alloc_status, 'delivery_linked'
        )
        ON CONFLICT (payment_id, invoice_id, COALESCE(delivery_id, '00000000-0000-0000-0000-000000000000'::uuid))
        DO UPDATE SET allocated_amount = EXCLUDED.allocated_amount,
                      allocation_status = EXCLUDED.allocation_status,
                      updated_at = now();
        RETURN;
    END IF;

    -- Direct invoice-level payment (delivery_id IS NULL):
    -- Deterministically allocate across all valid deliveries attached to this invoice
    SELECT COUNT(*) INTO v_del_count
    FROM public.deliveries
    WHERE invoice_id = p_invoice_id
      AND status NOT IN ('failed', 'cancelled', 'refused');

    IF v_del_count = 0 THEN
        INSERT INTO public.invoice_payment_allocations (
            payment_id, invoice_id, delivery_id, allocated_amount, allocation_status, allocation_kind
        ) VALUES (
            p_payment_id, p_invoice_id, NULL, ROUND(p_amount, 2), p_alloc_status, 'invoice_direct'
        )
        ON CONFLICT (payment_id, invoice_id, COALESCE(delivery_id, '00000000-0000-0000-0000-000000000000'::uuid))
        DO UPDATE SET allocated_amount = EXCLUDED.allocated_amount,
                      allocation_status = EXCLUDED.allocation_status,
                      updated_at = now();
        RETURN;
    END IF;

    FOR v_del IN
        SELECT *
        FROM public.deliveries
        WHERE invoice_id = p_invoice_id
          AND status NOT IN ('failed', 'cancelled', 'refused')
        ORDER BY delivery_date ASC NULLS LAST, sequence_order ASC, id ASC
        FOR UPDATE
    LOOP
        EXIT WHEN v_remaining <= 0.001;

        v_del_cap := CASE
            WHEN v_del.status IN ('delivered', 'partial') THEN COALESCE(v_del.delivered_amount, 0)
            ELSE COALESCE(v_del.total_amount, 0)
        END;

        -- Existing active + pending allocations or unallocated direct payments on this delivery
        WITH combined_del_pay AS (
            SELECT ipa.payment_id AS pid, ipa.allocated_amount AS amt
            FROM public.invoice_payment_allocations ipa
            WHERE ipa.delivery_id = v_del.id
              AND ipa.allocation_status IN ('active', 'pending')
            UNION ALL
            SELECT pay.id AS pid, pay.amount AS amt
            FROM public.payments pay
            WHERE pay.delivery_id = v_del.id
              AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                   OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
              AND NOT EXISTS (
                  SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
              )
        )
        SELECT COALESCE(SUM(amt), 0) INTO v_del_used FROM combined_del_pay;

        v_slice := LEAST(v_remaining, GREATEST(0::numeric, v_del_cap - v_del_used));
        IF v_slice > 0.001 THEN
            INSERT INTO public.invoice_payment_allocations (
                payment_id, invoice_id, delivery_id, allocated_amount, allocation_status, allocation_kind
            ) VALUES (
                p_payment_id, p_invoice_id, v_del.id, ROUND(v_slice, 2), p_alloc_status, 'invoice_pro_rata'
            )
            ON CONFLICT (payment_id, invoice_id, COALESCE(delivery_id, '00000000-0000-0000-0000-000000000000'::uuid))
            DO UPDATE SET allocated_amount = EXCLUDED.allocated_amount,
                          allocation_status = EXCLUDED.allocation_status,
                          updated_at = now();
            v_remaining := ROUND(v_remaining - v_slice, 2);
        END IF;
    END LOOP;

    -- If invoice net_amount exceeded linked deliveries cap and residual remains
    IF v_remaining > 0.001 THEN
        INSERT INTO public.invoice_payment_allocations (
            payment_id, invoice_id, delivery_id, allocated_amount, allocation_status, allocation_kind
        ) VALUES (
            p_payment_id, p_invoice_id, NULL, ROUND(v_remaining, 2), p_alloc_status, 'invoice_direct'
        )
        ON CONFLICT (payment_id, invoice_id, COALESCE(delivery_id, '00000000-0000-0000-0000-000000000000'::uuid))
        DO UPDATE SET allocated_amount = EXCLUDED.allocated_amount,
                      allocation_status = EXCLUDED.allocation_status,
                      updated_at = now();
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public._allocate_payment_to_invoice(UUID, UUID, UUID, NUMERIC, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._allocate_payment_to_invoice(UUID, UUID, UUID, NUMERIC, TEXT) TO service_role;

CREATE OR REPLACE FUNCTION public._recompute_financial_aggregates(
    p_delivery_id UUID DEFAULT NULL,
    p_invoice_id UUID DEFAULT NULL,
    p_picklist_id UUID DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_del record;
    v_inv record;
    v_pl record;
    v_inv_id uuid := p_invoice_id;
    v_settled numeric(12, 2) := 0;
    v_inv_billable numeric(12, 2) := 0;
    v_inv_settled numeric(12, 2) := 0;
    v_del_count_on_inv integer := 0;
    v_completed_parties_cnt integer := 0;
    v_total_parties_cnt integer := 0;
    v_pl_cash numeric(12, 2) := 0;
    v_pl_upi numeric(12, 2) := 0;
    v_pl_cheque numeric(12, 2) := 0;
    v_pl_collected numeric(12, 2) := 0;
    v_pl_credit numeric(12, 2) := 0;
BEGIN
    -- A. Refresh target delivery (if specified)
    IF p_delivery_id IS NOT NULL THEN
        SELECT * INTO v_del
        FROM public.deliveries
        WHERE id = p_delivery_id
        FOR UPDATE;

        IF FOUND THEN
            v_inv_id := COALESCE(v_inv_id, v_del.invoice_id);

            WITH del_realized AS (
                SELECT ipa.allocated_amount AS amt
                FROM public.invoice_payment_allocations ipa
                WHERE ipa.delivery_id = p_delivery_id
                  AND ipa.allocation_status = 'active'
                UNION ALL
                SELECT pay.amount AS amt
                FROM public.payments pay
                WHERE pay.delivery_id = p_delivery_id
                  AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                  AND NOT EXISTS (
                      SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
                  )
            )
            SELECT COALESCE(SUM(amt), 0) INTO v_settled FROM del_realized;

            UPDATE public.deliveries
            SET collected_amount = ROUND(v_settled, 2),
                updated_at = now()
            WHERE id = p_delivery_id;
        END IF;
    END IF;

    -- B. Refresh canonical invoice state + ALL deliveries linked to that invoice (never LIMIT 1)
    IF v_inv_id IS NOT NULL THEN
        SELECT * INTO v_inv
        FROM public.invoices
        WHERE id = v_inv_id
        FOR UPDATE;

        IF FOUND THEN
            -- Refresh collected_amount on any other deliveries tied to this invoice
            FOR v_del IN
                SELECT * FROM public.deliveries
                WHERE invoice_id = v_inv_id
                ORDER BY id
                FOR UPDATE
            LOOP
                v_del_count_on_inv := v_del_count_on_inv + 1;
                IF p_delivery_id IS NULL OR v_del.id <> p_delivery_id THEN
                    WITH other_del_realized AS (
                        SELECT ipa.allocated_amount AS amt
                        FROM public.invoice_payment_allocations ipa
                        WHERE ipa.delivery_id = v_del.id
                          AND ipa.allocation_status = 'active'
                        UNION ALL
                        SELECT pay.amount AS amt
                        FROM public.payments pay
                        WHERE pay.delivery_id = v_del.id
                          AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                          AND NOT EXISTS (
                              SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
                          )
                    )
                    SELECT COALESCE(SUM(amt), 0) INTO v_settled FROM other_del_realized;

                    UPDATE public.deliveries
                    SET collected_amount = ROUND(v_settled, 2),
                        updated_at = now()
                    WHERE id = v_del.id;
                END IF;
            END LOOP;

            -- Compute total settled at the canonical invoice level without double counting
            WITH inv_realized AS (
                SELECT ipa.allocated_amount AS amt
                FROM public.invoice_payment_allocations ipa
                WHERE ipa.invoice_id = v_inv_id
                  AND ipa.allocation_status = 'active'
                UNION ALL
                SELECT pay.amount AS amt
                FROM public.payments pay
                WHERE (pay.invoice_id = v_inv_id OR pay.delivery_id IN (SELECT d.id FROM public.deliveries d WHERE d.invoice_id = v_inv_id))
                  AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                  AND NOT EXISTS (
                      SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
                  )
            )
            SELECT COALESCE(SUM(amt), 0) INTO v_inv_settled FROM inv_realized;

            IF v_del_count_on_inv > 0 THEN
                SELECT COALESCE(SUM(
                    CASE
                        WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0)
                        WHEN d.status IN ('pending', 'out_for_delivery') THEN COALESCE(d.total_amount, 0)
                        ELSE 0
                    END
                ), 0)
                INTO v_inv_billable
                FROM public.deliveries d
                WHERE d.invoice_id = v_inv_id;

                UPDATE public.invoices
                SET status = CASE
                        WHEN v_inv_billable = 0 AND EXISTS (
                            SELECT 1 FROM public.deliveries d WHERE d.invoice_id = v_inv_id AND d.status IN ('refused', 'failed', 'cancelled')
                        ) AND NOT EXISTS (
                            SELECT 1 FROM public.deliveries d WHERE d.invoice_id = v_inv_id AND d.status IN ('delivered', 'partial', 'pending', 'out_for_delivery')
                        ) THEN 'pending'
                        WHEN v_inv_billable > 0 AND v_inv_settled >= v_inv_billable - 0.01 THEN 'paid'
                        WHEN v_inv_settled > 0 THEN 'partial'
                        WHEN EXISTS (
                            SELECT 1 FROM public.deliveries d WHERE d.invoice_id = v_inv_id AND d.status IN ('delivered', 'partial')
                        ) THEN 'delivered'
                        ELSE 'pending'
                    END,
                    updated_at = now()
                WHERE id = v_inv_id;
            ELSE
                -- Standalone invoice with zero deliveries
                v_inv_billable := COALESCE(v_inv.net_amount, v_inv.total_amount, 0);
                UPDATE public.invoices
                SET status = CASE
                        WHEN v_inv_billable > 0 AND v_inv_settled >= v_inv_billable - 0.01 THEN 'paid'
                        WHEN v_inv_settled > 0 THEN 'partial'
                        ELSE status
                    END,
                    updated_at = now()
                WHERE id = v_inv_id;
            END IF;
        END IF;
    END IF;

    -- C. Refresh Picklist operational aggregates ONLY if picklist is NOT closed/reconciled
    --    (Closed route financial snapshots stay frozen; P1-12)
    IF p_picklist_id IS NOT NULL THEN
        SELECT * INTO v_pl
        FROM public.picklists
        WHERE id = p_picklist_id
        FOR UPDATE;

        IF FOUND THEN
            -- Authoritative unique party union (P1-10: never GREATEST of separate distinct counts)
            SELECT COUNT(DISTINCT party_id)
            INTO v_total_parties_cnt
            FROM (
                SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = p_picklist_id
                UNION
                SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = p_picklist_id
            ) u;

            -- Completed unique party only when ALL of that party's deliveries on this picklist are finalized
            SELECT COUNT(*)
            INTO v_completed_parties_cnt
            FROM (
                SELECT d.party_id
                FROM public.deliveries d
                WHERE d.picklist_id = p_picklist_id
                GROUP BY d.party_id
                HAVING BOOL_AND(d.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled'))
            ) cp;

            IF v_pl.status IN ('draft', 'confirmed', 'assigned', 'in_progress')
               AND COALESCE(v_pl.financial_reconciliation_status, 'pending') = 'pending' THEN
                SELECT
                    COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0)
                INTO v_pl_cash, v_pl_upi, v_pl_cheque
                FROM public.payments pay
                WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) = p_picklist_id
                  AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding';

                v_pl_collected := v_pl_cash + v_pl_upi + v_pl_cheque;

                WITH per_del_pending AS (
                    SELECT
                        ipa.delivery_id,
                        COALESCE(SUM(CASE WHEN ipa.allocation_status = 'pending' THEN ipa.allocated_amount ELSE 0 END), 0) AS pending_amt
                    FROM public.invoice_payment_allocations ipa
                    WHERE ipa.delivery_id IS NOT NULL
                    GROUP BY ipa.delivery_id
                )
                SELECT COALESCE(SUM(
                    GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(d.collected_amount, 0) - COALESCE(pdp.pending_amt, 0))
                ), 0)
                INTO v_pl_credit
                FROM public.deliveries d
                LEFT JOIN per_del_pending pdp ON pdp.delivery_id = d.id
                WHERE d.picklist_id = p_picklist_id
                  AND d.status IN ('delivered', 'partial')
                  AND COALESCE(d.delivered_amount, 0) > 0;

                UPDATE public.picklists
                SET total_parties = v_total_parties_cnt,
                    completed_parties = v_completed_parties_cnt,
                    total_cash = ROUND(v_pl_cash, 2),
                    total_upi = ROUND(v_pl_upi, 2),
                    total_cheque = ROUND(v_pl_cheque, 2),
                    total_collected = ROUND(v_pl_collected, 2),
                    total_credit = ROUND(v_pl_credit, 2),
                    updated_at = now()
                WHERE id = p_picklist_id;
            ELSE
                -- Preserve historical financial snapshot on completed/reconciled picklists; only sync party counts if non-reconciled
                UPDATE public.picklists
                SET total_parties = v_total_parties_cnt,
                    completed_parties = v_completed_parties_cnt,
                    updated_at = now()
                WHERE id = p_picklist_id;
            END IF;
        END IF;
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public._recompute_financial_aggregates(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._recompute_financial_aggregates(UUID, UUID, UUID) TO service_role;

-- ── 5. RPC: record_party_payment_with_ledger ──────────────────────────────────

DROP FUNCTION IF EXISTS public.record_party_payment_with_ledger(UUID, NUMERIC, TEXT, UUID, UUID, UUID, UUID, UUID, TEXT, TEXT, DATE, TEXT, TEXT, DATE, TEXT);
DROP FUNCTION IF EXISTS public.record_party_payment_with_ledger(UUID, NUMERIC, TEXT, UUID, UUID, UUID, UUID, UUID, TEXT, TEXT, DATE, TEXT, TEXT, DATE, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.record_party_payment_with_ledger(
    p_party_id UUID,
    p_amount NUMERIC,
    p_payment_mode TEXT,
    p_worker_id UUID DEFAULT NULL,
    p_invoice_id UUID DEFAULT NULL,
    p_delivery_id UUID DEFAULT NULL,
    p_picklist_id UUID DEFAULT NULL,
    p_route_id UUID DEFAULT NULL,
    p_reference_number TEXT DEFAULT NULL,
    p_cheque_number TEXT DEFAULT NULL,
    p_cheque_date DATE DEFAULT NULL,
    p_cheque_bank TEXT DEFAULT NULL,
    p_notes TEXT DEFAULT NULL,
    p_payment_date DATE DEFAULT CURRENT_DATE,
    p_idempotency_key TEXT DEFAULT NULL,
    p_collection_scope TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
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
    -- 1. Authentication & verified role check BEFORE anything else (P0-2 & P0-5)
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

    -- 2. Input sanity validation before locks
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

    -- 3. Pre-resolve immutable identifying keys (no locks yet) so ALL entities lock in CANONICAL ORDER (P0-4):
    --    parties -> picklists -> invoices -> deliveries -> payments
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

    -- Check worker scope BEFORE idempotency leak (P0-5)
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

    -- 4. Normalized idempotency payload hash + transaction advisory serialization (P0-5)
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
                RAISE EXCEPTION 'Idempotency key conflict: "%" was already used for a different payment request.', v_trimmed_idemp
                    USING ERRCODE = '23505';
            ELSIF v_existing_payment.payload_hash IS NULL AND (
                v_existing_payment.party_id IS DISTINCT FROM p_party_id
                OR ROUND(v_existing_payment.amount, 2) IS DISTINCT FROM ROUND(p_amount, 2)
                OR v_existing_payment.payment_mode IS DISTINCT FROM p_payment_mode
                OR v_existing_payment.delivery_id IS DISTINCT FROM p_delivery_id
                OR v_existing_payment.invoice_id IS DISTINCT FROM p_invoice_id
            ) THEN
                RAISE EXCEPTION 'Idempotency key conflict: "%" was already used with conflicting parameters.', v_trimmed_idemp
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

    -- Concurrency-safe advisory locks for duplicate UTR / cheque references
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

    -- 5. Acquire row locks strictly in CANONICAL ORDER (P0-4):
    --    parties -> picklists -> invoices -> deliveries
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

    -- 6. Validate authoritative relationships & lifecycle checks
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

        -- Completed route lifecycle protection for Workers (P1-12):
        -- Worker cannot record current-route doorstep collections onto an already closed route
        IF v_is_worker AND v_picklist.id IS NOT NULL
           AND v_picklist.status IN ('completed', 'pending_reconciliation')
           AND COALESCE(p_collection_scope, '') <> 'prior_outstanding'
           AND COALESCE(v_delivery.delivery_date, v_picklist.date, v_delivery.delivered_at::date) >= v_effective_payment_date THEN
            RAISE EXCEPTION 'Route picklist % is already % and cannot accept same-day delivery collections.', v_picklist.picklist_number, v_picklist.status;
        END IF;

        v_assigned_worker_id := COALESCE(v_delivery.worker_id, v_picklist.worker_id, p_worker_id);

        -- Overpayment guard at delivery level (including active settled + pending cheques + pending UPI)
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

        -- Also check invoice-level cap if invoice exists (P0-7)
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
        -- Standalone party / invoice / picklist recovery payment (delivery_id IS NULL)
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

        -- Invoice-specific cap when invoice_id provided without delivery_id (P0-7)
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
            -- Pure party recovery against outstanding balance (P0-6 & P0-8)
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

    -- Physical receiver vs assigned worker vs authenticated recorder (P0-2)
    v_received_by_worker_id := CASE
        WHEN v_is_worker THEN v_current_worker
        ELSE p_worker_id
    END;

    -- Collection route attribution: never misattribute later office/prior recoveries onto a closed route trip cash bag (P1-9)
    IF v_resolved_scope = 'prior_outstanding' AND (v_picklist.id IS NULL OR v_picklist.status IN ('completed', 'pending_reconciliation')) THEN
        v_collected_picklist_id := NULL;
        v_collected_route_id := v_resolved_route_id;
    ELSE
        v_collected_picklist_id := v_resolved_picklist_id;
        v_collected_route_id := v_resolved_route_id;
    END IF;

    -- 7. Payment state assignment (P0-3): ONLY cash clears immediately; UPI & Cheque await verification/clearing
    IF p_payment_mode = 'cash' THEN
        v_status := 'collected';
        v_verification_status := 'not_required';
        v_alloc_status := 'active';
    ELSIF p_payment_mode = 'upi' THEN
        v_status := 'pending';
        v_verification_status := 'pending_verification';
        v_alloc_status := 'pending';
    ELSE -- cheque
        v_status := 'pending';
        v_verification_status := 'not_required';
        v_alloc_status := 'pending';
    END IF;

    -- 8. Insert payment record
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

    -- 9. Allocate to invoice & delivery canonically (P0-7)
    PERFORM public._allocate_payment_to_invoice(
        v_payment_id,
        v_resolved_invoice_id,
        p_delivery_id,
        ROUND(p_amount, 2),
        v_alloc_status
    );

    -- 10. Post ledger credit ONLY for immediate realized cash (P0-3: pending UPI & cheque await verify/clear!)
    IF p_payment_mode = 'cash' THEN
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

    -- 11. Recompute delivery, invoice, active picklist, and party balances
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

REVOKE EXECUTE ON FUNCTION public.record_party_payment_with_ledger(UUID, NUMERIC, TEXT, UUID, UUID, UUID, UUID, UUID, TEXT, TEXT, DATE, TEXT, TEXT, DATE, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_party_payment_with_ledger(UUID, NUMERIC, TEXT, UUID, UUID, UUID, UUID, UUID, TEXT, TEXT, DATE, TEXT, TEXT, DATE, TEXT, TEXT) TO authenticated, service_role;

-- ── 6. RPCs: verify_upi_payment_with_ledger & reject_upi_payment_with_ledger ──

CREATE OR REPLACE FUNCTION public.verify_upi_payment_with_ledger(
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
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may verify online/UPI payments.' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_actor := COALESCE(v_actor_uid::text, p_actor_id, 'admin');
    END IF;

    IF p_payment_id IS NULL THEN
        RAISE EXCEPTION 'Payment ID is required.';
    END IF;

    SELECT id, party_id, delivery_id, invoice_id, picklist_id INTO v_pre_pay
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
    IF v_payment.payment_mode <> 'upi' THEN
        RAISE EXCEPTION 'Payment % is not an online/UPI payment (mode: %)', p_payment_id, v_payment.payment_mode;
    END IF;

    IF v_payment.verification_status = 'verified' AND v_payment.status IN ('cleared', 'collected') THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_verified', true,
            'payment_id', p_payment_id,
            'status', v_payment.status,
            'verification_status', v_payment.verification_status,
            'party_outstanding', public._compute_party_outstanding_internal(v_payment.party_id)
        );
    END IF;

    IF v_payment.status IN ('reversed', 'bounced', 'cancelled', 'rejected') OR v_payment.verification_status = 'rejected' THEN
        RAISE EXCEPTION 'Cannot verify payment % in status "%" / "%".', p_payment_id, v_payment.status, v_payment.verification_status;
    END IF;

    UPDATE public.payments
    SET status = 'cleared',
        verification_status = 'verified',
        verified_at = now(),
        verified_by = v_actor_uid,
        cleared_at = COALESCE(cleared_at, now()),
        notes = CASE WHEN NULLIF(trim(COALESCE(p_notes, '')), '') IS NOT NULL THEN COALESCE(notes || ' | Verified: ', 'Verified: ') || trim(p_notes) ELSE notes END,
        updated_at = now()
    WHERE id = p_payment_id;

    UPDATE public.invoice_payment_allocations
    SET allocation_status = 'active',
        updated_at = now()
    WHERE payment_id = p_payment_id
      AND allocation_status = 'pending';

    -- Post payment ledger credit EXACTLY ONCE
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
            v_payment.reference_number,
            'UPI payment verified (UTR: ' || COALESCE(v_payment.reference_number, 'N/A') || ')',
            v_actor,
            'upi_ver:' || p_payment_id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;

        v_ledger_amt := -v_payment.amount;
    END IF;

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_payment.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, v_ledger_amt);

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'financial', 'upi_verified', 'success',
        'UPI payment ' || p_payment_id || ' (UTR: ' || COALESCE(v_payment.reference_number, '') || ', ₹' || v_payment.amount || ') verified.',
        'payment', p_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', p_payment_id,
        'status', 'cleared',
        'verification_status', 'verified',
        'amount', v_payment.amount,
        'party_id', v_payment.party_id,
        'party_outstanding', v_new_outstanding
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.verify_upi_payment_with_ledger(UUID, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.verify_upi_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.reject_upi_payment_with_ledger(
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
    v_orig_credit numeric(12, 2) := 0;
    v_existing_rev numeric(12, 2) := 0;
    v_net_rev numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2);
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor_uid := NULL;
        v_actor := COALESCE(p_actor_id, 'service_role');
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may reject online/UPI payments.' USING ERRCODE = '42501';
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

    SELECT id, party_id, delivery_id, invoice_id, picklist_id INTO v_pre_pay
    FROM public.payments WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id;
    END IF;
    IF v_pre_pay.delivery_id IS NOT NULL AND v_pre_pay.picklist_id IS NULL THEN
        SELECT picklist_id INTO v_pre_del_picklist_id FROM public.deliveries WHERE id = v_pre_pay.delivery_id;
    END IF;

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
    IF v_payment.payment_mode <> 'upi' THEN
        RAISE EXCEPTION 'Payment % is not an online/UPI payment (mode: %)', p_payment_id, v_payment.payment_mode;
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

    -- Reversal debit ONLY if a valid credit actually existed (never insert reversal for pending_verification!)
    SELECT COALESCE(SUM(amount), 0) INTO v_orig_credit
    FROM public.party_financial_ledger
    WHERE payment_id = p_payment_id AND entry_type = 'payment' AND direction = 'credit' AND status = 'valid';

    SELECT COALESCE(SUM(amount), 0) INTO v_existing_rev
    FROM public.party_financial_ledger
    WHERE payment_id = p_payment_id AND entry_type = 'payment_reversal' AND direction = 'debit' AND status = 'valid';

    v_net_rev := GREATEST(0, v_orig_credit - v_existing_rev);
    IF v_net_rev > 0 THEN
        INSERT INTO public.party_financial_ledger (
            party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
            entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
        ) VALUES (
            v_payment.party_id, v_payment.invoice_id, v_payment.delivery_id, p_payment_id,
            v_payment.picklist_id, v_payment.route_id,
            'payment_reversal', v_net_rev, 'debit', 'valid',
            'REJ:' || p_payment_id::text,
            'UPI payment rejected: ' || trim(p_reason),
            v_actor,
            'upi_rej:' || p_payment_id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;
    END IF;

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_payment.picklist_id);
    IF v_payment.collected_picklist_id IS NOT NULL
       AND v_payment.collected_picklist_id IS DISTINCT FROM v_payment.picklist_id THEN
        PERFORM public._recompute_financial_aggregates(NULL, NULL, v_payment.collected_picklist_id);
    END IF;
    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, v_net_rev);

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'financial', 'upi_rejected', 'warning',
        'UPI payment ' || p_payment_id || ' (UTR: ' || COALESCE(v_payment.reference_number, '') || ', ₹' || v_payment.amount || ') rejected. Reason: ' || trim(p_reason),
        'payment', p_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', p_payment_id,
        'status', 'rejected',
        'verification_status', 'rejected',
        'ledger_reversed_amount', v_net_rev,
        'party_outstanding', v_new_outstanding
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.reject_upi_payment_with_ledger(UUID, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.reject_upi_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

-- ── 7. RPC: complete_delivery_with_ledger ─────────────────────────────────────
-- Canonical lock order: party -> picklist -> invoice -> delivery -> delivery_items -> payments
-- Enforces unique exact delivery_item_id coverage, zero-item/zero-value checks,
-- cross-path existing payment + credit validation, and pending UPI state machine.

DROP FUNCTION IF EXISTS public.complete_delivery_with_ledger(uuid, uuid, jsonb, text, numeric, text, text, date, text, text);
DROP FUNCTION IF EXISTS public.complete_delivery_with_ledger(uuid, uuid, jsonb, text, numeric, text, text, date, text, text, jsonb);

CREATE OR REPLACE FUNCTION public.complete_delivery_with_ledger(
    p_delivery_id uuid,
    p_worker_id uuid,
    p_items jsonb,
    p_payment_mode text DEFAULT 'cash',
    p_payment_amount numeric DEFAULT 0,
    p_reference_number text DEFAULT NULL,
    p_cheque_number text DEFAULT NULL,
    p_cheque_date date DEFAULT NULL,
    p_cheque_bank text DEFAULT NULL,
    p_notes text DEFAULT NULL,
    p_payments jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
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
    v_veh_stock numeric;
    v_item_count integer;
    v_input_count integer;
    v_ordered_items_sum numeric := 0;
    v_delivered_items_sum numeric := 0;
    v_final_delivered_amount numeric := 0;
    v_all_delivered boolean := true;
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
BEGIN
    -- 0. Verified caller auth (P0-2)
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

    -- 1. Pre-fetch FKs without locks to establish CANONICAL LOCK ORDER (P0-4):
    --    parties -> picklists -> invoices -> deliveries -> delivery_items -> payments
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

    -- Horizontal scope check & completed-route protection (P0-2 & P1-12)
    IF v_is_worker THEN
        IF v_delivery.worker_id IS DISTINCT FROM v_current_worker
           AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
            RAISE EXCEPTION 'Unauthorized: Authenticated worker % is not assigned to delivery %', v_current_worker, p_delivery_id USING ERRCODE = '42501';
        END IF;
        IF v_picklist.status = 'completed' OR v_picklist.financial_reconciliation_status IN ('reconciled', 'discrepancy') THEN
            RAISE EXCEPTION 'Unauthorized: Route picklist % is already closed (%).', v_picklist.picklist_number, v_picklist.status USING ERRCODE = '42501';
        END IF;
    END IF;

    -- Idempotent completion check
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

    -- 2. Validate delivery_items payload completeness and uniqueness (P1-11)
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
        RAISE EXCEPTION 'Delivery items array is required';
    END IF;

    SELECT count(*) INTO v_item_count FROM public.delivery_items WHERE delivery_id = p_delivery_id;
    v_input_count := jsonb_array_length(p_items);

    IF v_item_count <> v_input_count THEN
        RAISE EXCEPTION 'Item count mismatch: expected %, received %', v_item_count, v_input_count;
    END IF;

    IF v_item_count = 0 THEN
        -- Zero-item delivery handling (P1-11)
        IF COALESCE(v_delivery.total_amount, 0) > 0 THEN
            RAISE EXCEPTION 'Delivery % has total_amount ₹% but zero delivery_items; cannot complete without items.',
                p_delivery_id, v_delivery.total_amount;
        END IF;
        v_all_delivered := false;
        v_all_zero := true;
        v_final_status := 'refused';
        v_final_delivered_amount := 0;
    ELSE
        -- Lock all items deterministically in ID order first (P0-4)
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

            v_ordered_items_sum := v_ordered_items_sum + (v_item.ordered_qty * v_item_rate);
            v_delivered_items_sum := v_delivered_items_sum + (v_del_qty * v_item_rate);

            -- Unresolved SKU/product block whenever physical movement occurs (P1-11: zero fabricated movements)
            IF (v_phys_del > 0 OR v_phys_dam > 0) THEN
                IF v_item.sku IS NULL OR trim(v_item.sku) = '' THEN
                    RAISE EXCEPTION 'Product identity unresolved: SKU is null or empty for item % (%). Admin review required.',
                        COALESCE(v_item.product_name, 'Unknown'), v_item_id;
                END IF;
                IF v_item.product_id IS NULL THEN
                    RAISE EXCEPTION 'Product identity unresolved: product_id is null for item % (SKU: %). Admin review required.',
                        COALESCE(v_item.product_name, 'Unknown'), v_item.sku;
                END IF;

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
                amount = v_del_qty * v_item_rate
            WHERE id = v_item_id;

            IF v_del_qty <> v_item.ordered_qty OR v_del_free <> v_item.free_quantity THEN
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

        IF v_all_delivered THEN
            v_final_status := 'delivered';
            v_final_delivered_amount := COALESCE(NULLIF(v_delivery.total_amount, 0), v_delivered_items_sum);
        ELSIF v_all_zero THEN
            v_final_status := 'refused';
            v_final_delivered_amount := 0;
        ELSE
            v_final_status := 'partial';
            IF v_delivery.total_amount > 0 AND v_ordered_items_sum > 0 THEN
                v_final_delivered_amount := ROUND(v_delivery.total_amount * (v_delivered_items_sum / v_ordered_items_sum), 2);
            ELSE
                v_final_delivered_amount := v_delivered_items_sum;
            END IF;
        END IF;
    END IF;

    -- 3. Gather all pre-existing active + pending payments on this delivery & linked invoice (P0-6!)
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

    -- Guard: if refused / partial lowered billable value BELOW pre-collected Admin payment
    IF v_existing_del_covered > v_final_delivered_amount + 0.01 THEN
        RAISE EXCEPTION 'Existing pre-recorded payments ₹% exceed final delivered value ₹%. Reverse/adjust prior payment before finalizing as %.',
            v_existing_del_covered, v_final_delivered_amount, v_final_status;
    END IF;

    -- 4. Insert single authoritative SALE debit in party_financial_ledger (never duplicated)
    IF v_final_delivered_amount > 0 AND v_final_status IN ('delivered', 'partial') THEN
        IF NOT EXISTS (
            SELECT 1 FROM public.party_financial_ledger
            WHERE delivery_id = p_delivery_id
              AND entry_type = 'sale'
              AND status = 'valid'
        ) THEN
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
                'sale:' || p_delivery_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            GET DIAGNOSTICS v_idx = ROW_COUNT;
            IF v_idx > 0 THEN
                v_sale_inserted := true;
                v_ledger_delta := v_ledger_delta + ROUND(v_final_delivered_amount, 2);
            END IF;
            v_idx := 0;
        END IF;
    END IF;

    -- 5. Pre-validate split or single payment payload (P0-6 cumulative overpayment & split credit validation)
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

        -- Execute verified split lines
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
                v_pay_status := 'collected';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'active';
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

                IF v_pay_mode = 'cash' THEN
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
                        'ledg:' || p_delivery_id::text || ':' || v_idx::text
                    ) ON CONFLICT (idempotency_key) DO NOTHING;

                    v_ledger_delta := v_ledger_delta - ROUND(v_pay_amt, 2);
                END IF;
            END IF;
        END LOOP;
    ELSE
        -- Single payment path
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
                v_pay_status := 'collected';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'active';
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

                IF v_pay_mode = 'cash' THEN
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
                        'ledg:' || p_delivery_id::text || ':1'
                    ) ON CONFLICT (idempotency_key) DO NOTHING;

                    v_ledger_delta := v_ledger_delta - ROUND(p_payment_amount, 2);
                END IF;
            END IF;
        END IF;
    END IF;

    -- 6. Finalize delivery status & recompute invoice/picklist/party aggregates
    UPDATE public.deliveries
    SET status = v_final_status,
        delivery_date = COALESCE(delivery_date, v_effective_delivery_date),
        delivered_at = now(),
        delivered_amount = ROUND(v_final_delivered_amount, 2),
        returned_amount = GREATEST(0, total_amount - ROUND(v_final_delivered_amount, 2)),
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
        'returned_amount', GREATEST(0, v_delivery.total_amount - ROUND(v_final_delivered_amount, 2)),
        'is_explicit_credit', v_is_explicit_credit,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.complete_delivery_with_ledger(uuid, uuid, jsonb, text, numeric, text, text, date, text, text, jsonb) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.complete_delivery_with_ledger(uuid, uuid, jsonb, text, numeric, text, text, date, text, text, jsonb) TO authenticated, service_role;

-- ── 8. Non-Destructive Reversal, Cheque Lifecycle & Replaced Admin Cancel/Reverse ─

CREATE OR REPLACE FUNCTION public._internal_reverse_or_cancel_payment(
    p_payment_id UUID,
    p_reason TEXT,
    p_actor TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_payment record;
    v_orig_credit numeric(12, 2) := 0;
    v_existing_rev numeric(12, 2) := 0;
    v_net_rev numeric(12, 2) := 0;
    v_target_status text;
    v_new_outstanding numeric(12, 2);
BEGIN
    IF p_payment_id IS NULL THEN
        RAISE EXCEPTION 'Payment ID is required.';
    END IF;
    IF p_reason IS NULL OR trim(p_reason) = '' THEN
        RAISE EXCEPTION 'Correction / reversal reason is required.';
    END IF;

    SELECT id, party_id, delivery_id, invoice_id, picklist_id INTO v_pre_pay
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

    IF v_payment.status IN ('reversed', 'cancelled', 'rejected') THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_reversed', true,
            'payment_id', p_payment_id,
            'status', v_payment.status,
            'message', 'Payment is already reversed/cancelled'
        );
    END IF;

    IF v_payment.status = 'bounced' THEN
        RAISE EXCEPTION 'Cannot reverse a bounced cheque payment';
    END IF;

    -- Inspect ACTUAL ledger credit entries for this payment (P0-1: handles legacy bogus 'credit', pending cheques, pending UPI safely!)
    SELECT COALESCE(SUM(amount), 0) INTO v_orig_credit
    FROM public.party_financial_ledger
    WHERE payment_id = p_payment_id AND entry_type = 'payment' AND direction = 'credit' AND status = 'valid';

    SELECT COALESCE(SUM(amount), 0) INTO v_existing_rev
    FROM public.party_financial_ledger
    WHERE payment_id = p_payment_id AND entry_type = 'payment_reversal' AND direction = 'debit' AND status = 'valid';

    v_net_rev := GREATEST(0, v_orig_credit - v_existing_rev);
    v_target_status := CASE WHEN v_net_rev > 0 THEN 'reversed' ELSE 'cancelled' END;

    UPDATE public.payments
    SET status = v_target_status,
        reversed_at = now(),
        reversed_by = p_actor,
        reversal_reason = trim(p_reason),
        updated_at = now()
    WHERE id = p_payment_id;

    UPDATE public.invoice_payment_allocations
    SET allocation_status = 'released',
        updated_at = now()
    WHERE payment_id = p_payment_id
      AND allocation_status <> 'released';

    IF v_net_rev > 0 THEN
        INSERT INTO public.party_financial_ledger (
            party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
            entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
        ) VALUES (
            v_payment.party_id, v_payment.invoice_id, v_payment.delivery_id, v_payment.id,
            v_payment.picklist_id, v_payment.route_id, 'payment_reversal', v_net_rev,
            'debit', 'valid', 'REV:' || p_payment_id::text,
            'Payment ' || v_target_status || ': ' || trim(p_reason),
            p_actor, 'rev:' || p_payment_id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;
    END IF;

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_payment.picklist_id);
    IF v_payment.collected_picklist_id IS NOT NULL
       AND v_payment.collected_picklist_id IS DISTINCT FROM v_payment.picklist_id THEN
        PERFORM public._recompute_financial_aggregates(NULL, NULL, v_payment.collected_picklist_id);
    END IF;
    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, v_net_rev);

    PERFORM public.log_system_event(
        p_actor,
        'Admin/Master',
        'master',
        'financial',
        'payment_' || v_target_status,
        'warning',
        'Payment ' || p_payment_id || ' (' || v_payment.payment_mode || ', ₹' || v_payment.amount || ') ' || v_target_status || ' [ledger_debit=₹' || v_net_rev || ']. Reason: ' || trim(p_reason) || '. Outstanding: ₹' || v_new_outstanding,
        'payment',
        p_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', p_payment_id,
        'status', v_target_status,
        'reversed_amount', v_payment.amount,
        'ledger_debit_posted', v_net_rev,
        'party_id', v_payment.party_id,
        'new_party_outstanding', v_new_outstanding,
        'new_outstanding', v_new_outstanding,
        'reversal_reason', trim(p_reason)
    );
END;
$$;

REVOKE ALL ON FUNCTION public._internal_reverse_or_cancel_payment(UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._internal_reverse_or_cancel_payment(UUID, TEXT, TEXT) TO service_role;

CREATE OR REPLACE FUNCTION public.reverse_payment_with_ledger(
    p_payment_id UUID,
    p_actor_id TEXT DEFAULT NULL,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_actor text;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := COALESCE(p_actor_id, 'service_role');
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may reverse payments.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, p_actor_id, 'admin');
    END IF;

    RETURN public._internal_reverse_or_cancel_payment(p_payment_id, p_reason, v_actor);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.reverse_payment_with_ledger(UUID, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.reverse_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

-- Admin-only controlled deletion strictly for confirmed test or erroneous records
-- with NO genuine financial effects (unsettled pending cheques, unverified/rejected
-- UPI, cancelled rows, or legacy bogus credit entries on open/unreconciled routes).
-- Genuine financial transactions (collected cash, cleared cheques, verified UPI,
-- bounced cheques, or closed/reconciled routes) are blocked and must use
-- reverse_payment_with_ledger (audited reversal).
DROP FUNCTION IF EXISTS public.admin_delete_payment(UUID, TEXT);

CREATE OR REPLACE FUNCTION public.admin_delete_payment(
    p_payment_id UUID,
    p_reason TEXT DEFAULT NULL,
    p_confirm BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_actor text;
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_payment record;
    v_pl_id uuid;
    v_pl_rec record;
    v_effective_picklist_id uuid;
    v_has_non_payment_ledger boolean := false;
    v_is_genuine_financial boolean := false;
    v_orig_credit numeric(12, 2) := 0;
    v_ledger_deleted_count int := 0;
    v_new_outstanding numeric(12, 2);
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master can delete payment records.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, 'admin');
    END IF;

    IF p_payment_id IS NULL THEN
        RAISE EXCEPTION 'Payment ID is required.';
    END IF;
    IF p_confirm IS NOT TRUE THEN
        RAISE EXCEPTION 'Explicit deletion confirmation (p_confirm = true) is required.';
    END IF;
    IF p_reason IS NULL OR trim(p_reason) = '' THEN
        RAISE EXCEPTION 'Mandatory correction reason is required for payment deletion.';
    END IF;

    SELECT id, party_id, delivery_id, invoice_id, picklist_id, collected_picklist_id
      INTO v_pre_pay
    FROM public.payments
    WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found.', p_payment_id;
    END IF;

    IF v_pre_pay.delivery_id IS NOT NULL THEN
        SELECT picklist_id INTO v_pre_del_picklist_id FROM public.deliveries WHERE id = v_pre_pay.delivery_id;
    END IF;

    -- Canonical lock order: parties -> picklists -> invoices -> deliveries -> payments
    PERFORM 1 FROM public.parties WHERE id = v_pre_pay.party_id FOR UPDATE;

    FOR v_pl_id IN
        SELECT DISTINCT u.pl_id
        FROM (
            VALUES (v_pre_pay.picklist_id), (v_pre_pay.collected_picklist_id), (v_pre_del_picklist_id)
        ) AS u(pl_id)
        WHERE u.pl_id IS NOT NULL
        ORDER BY u.pl_id
    LOOP
        SELECT id, picklist_number, status, financial_reconciliation_status
          INTO v_pl_rec
        FROM public.picklists
        WHERE id = v_pl_id
        FOR UPDATE;

        IF FOUND AND (
            v_pl_rec.status = 'completed'
            OR COALESCE(v_pl_rec.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed')
        ) THEN
            RAISE EXCEPTION 'Cannot permanently delete payment on completed/reconciled route (%). Use Audited Reversal (reverse_payment_with_ledger).', COALESCE(v_pl_rec.picklist_number, v_pl_id::text)
                USING ERRCODE = '42501';
        END IF;
    END LOOP;

    IF v_pre_pay.invoice_id IS NOT NULL THEN
        PERFORM 1 FROM public.invoices WHERE id = v_pre_pay.invoice_id FOR UPDATE;
    END IF;
    IF v_pre_pay.delivery_id IS NOT NULL THEN
        PERFORM 1 FROM public.deliveries WHERE id = v_pre_pay.delivery_id FOR UPDATE;
    END IF;

    SELECT * INTO v_payment FROM public.payments WHERE id = p_payment_id FOR UPDATE;

    SELECT EXISTS (
        SELECT 1
        FROM public.party_financial_ledger
        WHERE payment_id = p_payment_id
          AND entry_type IN ('payment_reversal', 'cheque_bounce', 'credit_adjustment')
    ) INTO v_has_non_payment_ledger;

    IF v_has_non_payment_ledger OR v_payment.status IN ('reversed', 'bounced') THEN
        RAISE EXCEPTION 'Cannot permanently delete a payment with reversal, bounce, or adjustment history. Original audit history must remain intact.'
            USING ERRCODE = '42501';
    END IF;

    v_is_genuine_financial :=
        (v_payment.payment_mode = 'cash' AND v_payment.status IN ('collected', 'cleared'))
        OR (v_payment.payment_mode = 'cheque' AND v_payment.status = 'cleared')
        OR (
            v_payment.payment_mode = 'upi'
            AND v_payment.status IN ('collected', 'cleared')
            AND COALESCE(v_payment.verification_status, 'not_required') NOT IN ('pending_verification', 'rejected')
        );

    IF v_is_genuine_financial THEN
        RAISE EXCEPTION 'Cannot permanently delete a genuine settled financial transaction (% / %). Use Audited Reversal (reverse_payment_with_ledger) instead.', v_payment.payment_mode, v_payment.status
            USING ERRCODE = '42501';
    END IF;

    -- Inspect any pre-051 erroneous ledger credit tied only to this unverified/bogus payment
    SELECT COALESCE(SUM(amount), 0) INTO v_orig_credit
    FROM public.party_financial_ledger
    WHERE payment_id = p_payment_id
      AND entry_type = 'payment'
      AND direction = 'credit'
      AND status = 'valid';

    -- Scoped single-record authorization context verified inside triggers
    PERFORM set_config('distrotrack.delete_target_payment_id', p_payment_id::text, true);
    PERFORM set_config('distrotrack.delete_reason', trim(p_reason), true);
    PERFORM set_config('distrotrack.delete_confirmed', 'true', true);

    DELETE FROM public.invoice_payment_allocations
    WHERE payment_id = p_payment_id;

    DELETE FROM public.party_financial_ledger
    WHERE payment_id = p_payment_id
      AND entry_type = 'payment';
    GET DIAGNOSTICS v_ledger_deleted_count = ROW_COUNT;

    DELETE FROM public.payments
    WHERE id = p_payment_id;

    PERFORM set_config('distrotrack.delete_target_payment_id', '', true);
    PERFORM set_config('distrotrack.delete_reason', '', true);
    PERFORM set_config('distrotrack.delete_confirmed', '', true);

    v_effective_picklist_id := COALESCE(v_payment.picklist_id, v_pre_del_picklist_id);

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_effective_picklist_id);
    IF v_payment.collected_picklist_id IS NOT NULL
       AND v_payment.collected_picklist_id IS DISTINCT FROM v_effective_picklist_id THEN
        PERFORM public._recompute_financial_aggregates(NULL, NULL, v_payment.collected_picklist_id);
    END IF;

    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, v_orig_credit);

    PERFORM public.log_system_event(
        v_actor,
        'Admin/Master',
        'master',
        'financial',
        'payment_deleted',
        'warning',
        'Controlled delete of unsettled/erroneous payment ' || p_payment_id
            || ' (' || v_payment.payment_mode || ', status=' || v_payment.status
            || ', verif=' || COALESCE(v_payment.verification_status, 'n/a')
            || ', ₹' || v_payment.amount
            || ', ledger_rows_removed=' || v_ledger_deleted_count
            || ', ledger_credits_restored=₹' || v_orig_credit
            || '). Reason: ' || trim(p_reason)
            || '. Party outstanding: ₹' || v_new_outstanding,
        'payment',
        p_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'action', 'deleted',
        'payment_id', p_payment_id,
        'amount', v_payment.amount,
        'payment_mode', v_payment.payment_mode,
        'previous_status', v_payment.status,
        'party_id', v_payment.party_id,
        'ledger_rows_removed', v_ledger_deleted_count,
        'ledger_credits_restored', v_orig_credit,
        'new_party_outstanding', v_new_outstanding,
        'new_outstanding', v_new_outstanding,
        'deleted_by', v_actor,
        'reason', trim(p_reason),
        'message', 'Confirmed unsettled/erroneous payment deleted and all affected balances/totals reconciled.'
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.admin_delete_payment(UUID, TEXT, BOOLEAN) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_delete_payment(UUID, TEXT, BOOLEAN) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.update_cheque_status(
    p_payment_id UUID,
    p_status TEXT,
    p_actor_id TEXT DEFAULT NULL,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_payment record;
    v_ledger_amt numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2);
    v_actor text;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := COALESCE(p_actor_id, 'service_role');
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may update cheque status.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, p_actor_id, 'admin');
    END IF;

    IF p_status NOT IN ('cleared', 'bounced') THEN
        RAISE EXCEPTION 'Cheque status can only be updated to "cleared" or "bounced"';
    END IF;

    SELECT id, party_id, delivery_id, invoice_id, picklist_id INTO v_pre_pay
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
    IF v_payment.payment_mode <> 'cheque' THEN
        RAISE EXCEPTION 'Payment % is not a cheque (mode: %)', p_payment_id, v_payment.payment_mode;
    END IF;

    IF v_payment.status = p_status THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_in_status', true,
            'status', v_payment.status,
            'party_outstanding', CASE
                WHEN public._party_has_incomplete_ledger(v_payment.party_id) THEN COALESCE((SELECT outstanding_amount FROM public.parties WHERE id = v_payment.party_id), 0)
                ELSE public._compute_party_outstanding_internal(v_payment.party_id)
            END
        );
    END IF;

    IF v_payment.status = 'cleared' AND p_status = 'bounced' THEN
        RAISE EXCEPTION 'Cleared cheques cannot be marked bounced directly. Use authorized reversal.';
    END IF;

    IF v_payment.status IN ('bounced', 'reversed', 'cancelled', 'rejected') THEN
        RAISE EXCEPTION 'Payment in status "%" cannot be updated.', v_payment.status;
    END IF;

    IF p_status = 'cleared' THEN
        UPDATE public.payments
        SET status = 'cleared',
            cleared_at = now(),
            updated_at = now()
        WHERE id = p_payment_id;

        UPDATE public.invoice_payment_allocations
        SET allocation_status = 'active',
            updated_at = now()
        WHERE payment_id = p_payment_id
          AND allocation_status = 'pending';

        IF NOT EXISTS (
            SELECT 1 FROM public.party_financial_ledger
            WHERE payment_id = p_payment_id AND entry_type = 'payment' AND direction = 'credit' AND status = 'valid'
        ) THEN
            INSERT INTO public.party_financial_ledger (
                party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
            ) VALUES (
                v_payment.party_id, v_payment.invoice_id, v_payment.delivery_id, p_payment_id,
                v_payment.picklist_id, v_payment.route_id,
                'payment', v_payment.amount, 'credit', 'valid', v_payment.cheque_number,
                'Cheque #' || COALESCE(v_payment.cheque_number, '') || ' cleared' || COALESCE(' (' || p_reason || ')', ''),
                v_actor, 'chk_clr:' || p_payment_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            v_ledger_amt := -v_payment.amount;
        END IF;

        PERFORM public.log_system_event(
            v_actor, 'Admin/Master', 'master', 'financial', 'cheque_cleared', 'success',
            'Cheque ' || COALESCE(v_payment.cheque_number, 'N/A') || ' for payment ' || p_payment_id || ' cleared (₹' || v_payment.amount || ')',
            'payment', p_payment_id::text
        );
    ELSE
        IF p_reason IS NULL OR trim(p_reason) = '' THEN
            RAISE EXCEPTION 'Bounce reason is required when marking cheque bounced.';
        END IF;

        UPDATE public.payments
        SET status = 'bounced',
            bounced_at = now(),
            bounce_reason = trim(p_reason),
            updated_at = now()
        WHERE id = p_payment_id;

        UPDATE public.invoice_payment_allocations
        SET allocation_status = 'released',
            updated_at = now()
        WHERE payment_id = p_payment_id
          AND allocation_status <> 'released';

        PERFORM public.log_system_event(
            v_actor, 'Admin/Master', 'master', 'financial', 'cheque_bounced', 'warning',
            'Cheque ' || COALESCE(v_payment.cheque_number, 'N/A') || ' for payment ' || p_payment_id || ' marked bounced. Reason: ' || trim(p_reason),
            'payment', p_payment_id::text
        );
    END IF;

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_payment.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, v_ledger_amt);

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', p_payment_id,
        'new_status', p_status,
        'amount', v_payment.amount,
        'party_id', v_payment.party_id,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.update_cheque_status(UUID, TEXT, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_cheque_status(UUID, TEXT, TEXT, TEXT) TO authenticated, service_role;

-- ── 9. Stock Check, Route Check-In & Legacy Reconciliation Alignment (P1-11 & P1-12) ─

CREATE OR REPLACE FUNCTION public.check_route_stock(
    p_picklist_id uuid
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_items jsonb := '[]'::jsonb;
    v_item record;
    v_total_loaded numeric := 0;
    v_total_delivered numeric := 0;
    v_total_delivered_free numeric := 0;
    v_total_damaged numeric := 0;
    v_total_returned numeric := 0;
    v_total_expected numeric := 0;
    v_movement_count integer := 0;
    v_warehouse_loaded numeric := 0;
    v_warehouse_returned numeric := 0;
    v_picklist record;
    v_current_worker uuid;
BEGIN
    IF auth.role() = 'service_role' THEN
        NULL;
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
    ELSIF NOT public.is_current_user_worker() AND NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_picklist FROM public.picklists WHERE id = p_picklist_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist % not found', p_picklist_id;
    END IF;

    v_current_worker := public.get_current_worker_id();
    IF public.is_current_user_worker() AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
        RAISE EXCEPTION 'Unauthorized: Authenticated worker % is not assigned to picklist %', v_current_worker, p_picklist_id USING ERRCODE = '42501';
    END IF;

    SELECT count(*) INTO v_movement_count FROM public.inventory_movements WHERE picklist_id = p_picklist_id;
    SELECT COALESCE(SUM(quantity), 0) INTO v_warehouse_loaded FROM public.inventory_movements WHERE picklist_id = p_picklist_id AND movement_type = 'route_load';
    SELECT COALESCE(SUM(quantity), 0) INTO v_warehouse_returned FROM public.inventory_movements WHERE picklist_id = p_picklist_id AND movement_type = 'route_return';

    FOR v_item IN
        WITH loaded AS (
            SELECT pli.product_id, pli.sku, SUM(pli.loaded_quantity) AS loaded_qty
            FROM public.picklist_load_items pli
            WHERE pli.picklist_id = p_picklist_id
            GROUP BY pli.product_id, pli.sku
        ),
        delivered_agg AS (
            SELECT
                di.product_id,
                COALESCE(SUM(di.delivered_qty), 0) AS comm_delivered_qty,
                COALESCE(SUM(COALESCE(di.delivered_free_qty, 0)), 0) AS free_delivered_qty,
                COALESCE(SUM(di.damaged_qty + COALESCE(di.damaged_free_qty, 0)), 0) AS damaged_qty
            FROM public.delivery_items di
            JOIN public.deliveries d ON d.id = di.delivery_id
            WHERE d.picklist_id = p_picklist_id
              AND d.status IN ('delivered', 'partial')
            GROUP BY di.product_id
        ),
        returned_ledger AS (
            SELECT product_id, COALESCE(SUM(quantity), 0) AS returned_qty
            FROM public.inventory_movements
            WHERE picklist_id = p_picklist_id AND movement_type = 'route_return'
            GROUP BY product_id
        )
        SELECT
            l.product_id,
            l.sku,
            p.name AS product_name,
            l.loaded_qty,
            COALESCE(da.comm_delivered_qty, 0) AS delivered_qty,
            COALESCE(da.free_delivered_qty, 0) AS delivered_free_qty,
            COALESCE(da.damaged_qty, 0) AS damaged_transit_qty,
            COALESCE(rl.returned_qty, 0) AS route_return_qty,
            -- Physical vehicle balance subtracts commercial + delivered FREE + damaged + returned (P1-11)
            (l.loaded_qty - COALESCE(da.comm_delivered_qty, 0) - COALESCE(da.free_delivered_qty, 0) - COALESCE(da.damaged_qty, 0) - COALESCE(rl.returned_qty, 0)) AS vehicle_balance,
            GREATEST(0, (l.loaded_qty - COALESCE(da.comm_delivered_qty, 0) - COALESCE(da.free_delivered_qty, 0) - COALESCE(da.damaged_qty, 0) - COALESCE(rl.returned_qty, 0))) AS expected_vehicle_qty
        FROM loaded l
        JOIN public.products p ON p.id = l.product_id
        LEFT JOIN delivered_agg da ON da.product_id = l.product_id
        LEFT JOIN returned_ledger rl ON rl.product_id = l.product_id
        ORDER BY l.sku
    LOOP
        v_total_loaded := v_total_loaded + v_item.loaded_qty;
        v_total_delivered := v_total_delivered + v_item.delivered_qty;
        v_total_delivered_free := v_total_delivered_free + v_item.delivered_free_qty;
        v_total_damaged := v_total_damaged + v_item.damaged_transit_qty;
        v_total_returned := v_total_returned + v_item.route_return_qty;
        v_total_expected := v_total_expected + v_item.expected_vehicle_qty;

        v_items := v_items || jsonb_build_object(
            'product_id', v_item.product_id,
            'sku', v_item.sku,
            'product_name', v_item.product_name,
            'loaded_qty', v_item.loaded_qty,
            'delivered_qty', v_item.delivered_qty,
            'delivered_free_qty', v_item.delivered_free_qty,
            'damaged_transit_qty', v_item.damaged_transit_qty,
            'route_return_qty', v_item.route_return_qty,
            'vehicle_balance', v_item.vehicle_balance,
            'expected_vehicle_qty', v_item.expected_vehicle_qty
        );
    END LOOP;

    RETURN jsonb_build_object(
        'picklist_id', p_picklist_id,
        'items', v_items,
        'total_loaded', v_total_loaded,
        'total_delivered', v_total_delivered,
        'total_delivered_free', v_total_delivered_free,
        'total_damaged', v_total_damaged,
        'total_returned', v_total_returned,
        'total_expected_return', v_total_expected,
        'vehicle_balance', v_total_expected,
        'warehouse_impact', jsonb_build_object(
            'loaded_from_warehouse', v_warehouse_loaded,
            'returned_to_warehouse', v_warehouse_returned
        ),
        'movement_counts', v_movement_count
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.check_route_stock(uuid) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_route_stock(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.submit_route_checkin_and_reconciliation(
    p_picklist_id uuid,
    p_worker_id uuid,
    p_return_items jsonb,
    p_actual_cash numeric DEFAULT 0,
    p_expenses jsonb DEFAULT '[]'::jsonb,
    p_stock_reason text DEFAULT NULL,
    p_cash_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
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

    -- Lock picklist then all deliveries deterministically (P0-4)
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

    -- 1. Validate & process physical stock returns (P1-11)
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

    -- Reject omitted expected stock items (P1-11)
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

    -- 2. Process expenses (worker expenses remain pending approval unless Admin/Master)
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

    -- 3. Authoritative route cash & collection expectation (strictly excludes credit, reversed, bounced, cancelled, rejected & office cash)
    SELECT COALESCE(SUM(amount), 0) INTO v_expected_cash
    FROM public.payments
    WHERE COALESCE(collected_picklist_id, picklist_id) = p_picklist_id
      AND COALESCE(collection_scope, 'unspecified') <> 'prior_outstanding'
      AND payment_mode = 'cash'
      AND status IN ('collected', 'cleared')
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

    -- Recompute pre-close operational totals BEFORE marking status completed/reconciled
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
$$;

REVOKE EXECUTE ON FUNCTION public.submit_route_checkin_and_reconciliation(uuid, uuid, jsonb, numeric, jsonb, text, text) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_route_checkin_and_reconciliation(uuid, uuid, jsonb, numeric, jsonb, text, text) TO authenticated, service_role;

-- Harden legacy fallback RPC reconcile_and_close_route_finances consistently (P1-12)
CREATE OR REPLACE FUNCTION public.reconcile_and_close_route_finances(
    p_picklist_id UUID,
    p_worker_id UUID,
    p_actual_cash NUMERIC,
    p_expenses JSONB DEFAULT '[]'::jsonb,
    p_discrepancy_authorized BOOLEAN DEFAULT false,
    p_discrepancy_reason TEXT DEFAULT NULL,
    p_actor_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_is_admin boolean := false;
    v_is_worker boolean := false;
    v_current_worker uuid;
    v_picklist record;
    v_unresolved_count integer := 0;
    v_expected_cash numeric(12, 2) := 0;
    v_expected_upi numeric(12, 2) := 0;
    v_expected_cheque numeric(12, 2) := 0;
    v_expected_credit numeric(12, 2) := 0;
    v_total_expenses numeric(12, 2) := 0;
    v_cash_expenses numeric(12, 2) := 0;
    v_net_cash_deposit numeric(12, 2) := 0;
    v_discrepancy numeric(12, 2) := 0;
    v_recon_status text;
    v_exp_item jsonb;
    v_exp_amt numeric;
    v_exp_cat text;
    v_exp_desc text;
    v_exp_method text;
    v_idx integer := 0;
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
            'already_reconciled', true,
            'financial_reconciliation_status', v_picklist.financial_reconciliation_status,
            'expected_cash', v_picklist.expected_cash,
            'actual_cash_returned', v_picklist.actual_cash_returned,
            'net_cash_deposit', v_picklist.net_cash_deposit,
            'cash_discrepancy', v_picklist.cash_discrepancy
        );
    END IF;

    PERFORM 1 FROM public.deliveries WHERE picklist_id = p_picklist_id ORDER BY id FOR UPDATE;

    SELECT count(*) INTO v_unresolved_count
    FROM public.deliveries
    WHERE picklist_id = p_picklist_id AND status IN ('pending', 'out_for_delivery');

    IF v_unresolved_count > 0 THEN
        RAISE EXCEPTION 'Cannot reconcile route: % delivery(ies) are still unresolved', v_unresolved_count;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_expected_cash
    FROM public.payments
    WHERE COALESCE(collected_picklist_id, picklist_id) = p_picklist_id
      AND COALESCE(collection_scope, 'unspecified') <> 'prior_outstanding'
      AND payment_mode = 'cash'
      AND status IN ('collected', 'cleared')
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
        SELECT ipa.delivery_id, COALESCE(SUM(CASE WHEN ipa.allocation_status IN ('active', 'pending') THEN ipa.allocated_amount ELSE 0 END), 0) AS cov
        FROM public.invoice_payment_allocations ipa WHERE ipa.delivery_id IS NOT NULL GROUP BY ipa.delivery_id
    )
    SELECT COALESCE(SUM(GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(pdc.cov, d.collected_amount, 0))), 0)
    INTO v_expected_credit
    FROM public.deliveries d LEFT JOIN per_del_cov pdc ON pdc.delivery_id = d.id
    WHERE d.picklist_id = p_picklist_id AND d.status IN ('delivered', 'partial');

    IF p_expenses IS NOT NULL AND jsonb_typeof(p_expenses) = 'array' AND jsonb_array_length(p_expenses) > 0 THEN
        FOR v_exp_item IN SELECT * FROM jsonb_array_elements(p_expenses) LOOP
            v_idx := v_idx + 1;
            v_exp_amt := COALESCE((v_exp_item->>'amount')::numeric, 0);
            IF v_exp_amt < 0 THEN RAISE EXCEPTION 'Negative expense rejected'; END IF;
            v_exp_cat := COALESCE(v_exp_item->>'category', 'Route Expense');
            v_exp_desc := v_exp_item->>'description';
            v_exp_method := COALESCE(v_exp_item->>'payment_method', 'cash');
            IF v_exp_method NOT IN ('cash', 'upi', 'bank', 'other') THEN v_exp_method := 'cash'; END IF;

            IF v_exp_amt > 0 THEN
                INSERT INTO public.expenses (
                    category, amount, date, payment_method, description, worker_id, route_id,
                    picklist_id, status, visible_to_worker, idempotency_key, approved_at, approved_by
                ) VALUES (
                    v_exp_cat, v_exp_amt, CURRENT_DATE, v_exp_method, v_exp_desc, v_picklist.worker_id, v_picklist.route_id,
                    p_picklist_id, CASE WHEN v_is_admin THEN 'approved' ELSE 'pending' END, true,
                    'exp:' || p_picklist_id::text || ':' || v_idx::text,
                    CASE WHEN v_is_admin THEN now() ELSE NULL END,
                    CASE WHEN v_is_admin THEN COALESCE(auth.uid()::text, p_actor_id, 'admin') ELSE NULL END
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;
        END LOOP;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_total_expenses FROM public.expenses WHERE picklist_id = p_picklist_id AND status = 'approved';
    SELECT COALESCE(SUM(amount), 0) INTO v_cash_expenses FROM public.expenses WHERE picklist_id = p_picklist_id AND status = 'approved' AND payment_method = 'cash';

    v_net_cash_deposit := v_expected_cash - v_cash_expenses;
    v_discrepancy := COALESCE(p_actual_cash, 0) - v_net_cash_deposit;

    IF ABS(v_discrepancy) > 0.01 THEN
        IF v_is_worker OR NOT v_is_admin THEN
            RAISE EXCEPTION 'Cash discrepancy of ₹% requires Owner or Master authorization.', v_discrepancy USING ERRCODE = '42501';
        END IF;
        IF NOT p_discrepancy_authorized THEN
            RAISE EXCEPTION 'Cash discrepancy of ₹% requires Owner or Master authorization.', v_discrepancy;
        END IF;
        v_recon_status := 'discrepancy';
    ELSE
        v_recon_status := 'reconciled';
    END IF;

    v_actor := COALESCE(auth.uid()::text, p_actor_id, v_picklist.worker_id::text);
    PERFORM public._recompute_financial_aggregates(NULL, NULL, p_picklist_id);

    UPDATE public.picklists
    SET expected_cash = v_expected_cash,
        actual_cash_returned = p_actual_cash,
        cash_discrepancy = v_discrepancy,
        total_expenses = v_total_expenses,
        net_cash_deposit = v_net_cash_deposit,
        expected_upi = v_expected_upi,
        expected_cheque = v_expected_cheque,
        expected_credit = v_expected_credit,
        financial_reconciled_at = now(),
        reconciled_by_worker_id = v_picklist.worker_id,
        financial_reconciliation_status = v_recon_status,
        updated_at = now()
    WHERE id = p_picklist_id;

    PERFORM public.log_system_event(
        v_actor, CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        CASE WHEN v_is_admin THEN 'master' ELSE 'worker' END,
        'reconciliation', 'route_finances_reconciled',
        CASE WHEN ABS(v_discrepancy) > 0.01 THEN 'warning' ELSE 'success' END,
        'Route financial reconciliation: ' || v_recon_status || ', Net cash ₹' || v_net_cash_deposit || ', Discrepancy ₹' || v_discrepancy,
        'picklist', p_picklist_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'picklist_id', p_picklist_id,
        'financial_reconciliation_status', v_recon_status,
        'expected_cash', v_expected_cash,
        'actual_cash_returned', p_actual_cash,
        'total_expenses', v_total_expenses,
        'cash_expenses', v_cash_expenses,
        'net_cash_deposit', v_net_cash_deposit,
        'cash_discrepancy', v_discrepancy,
        'expected_upi', v_expected_upi,
        'expected_cheque', v_expected_cheque,
        'expected_credit', v_expected_credit
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.reconcile_and_close_route_finances(UUID, UUID, NUMERIC, JSONB, BOOLEAN, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.reconcile_and_close_route_finances(UUID, UUID, NUMERIC, JSONB, BOOLEAN, TEXT, TEXT) TO authenticated, service_role;

-- ── 10. UOM-Verified WAC Helper & Reporting RPCs (P0-3, P0-7, P0-8, P1-9, P1-11) ─

CREATE OR REPLACE FUNCTION public.get_sku_wac_cost(p_sku text)
RETURNS numeric(12, 4)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_total_cost numeric := 0;
    v_total_ea_qty numeric := 0;
    v_has_unverified_uom boolean := false;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR (NOT public.is_current_user_admin_or_master() AND NOT public.is_current_user_worker()) THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
    END IF;

    SELECT
        COALESCE(SUM(CASE
            WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('DOZ', 'DZ', 'DOZEN') THEN im.total_cost
            WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('EA', 'PCS', 'PC', 'UNIT', 'NOS') THEN im.total_cost
            ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('DOZ', 'DZ', 'DOZEN') THEN im.quantity * 12.0
            WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('EA', 'PCS', 'PC', 'UNIT', 'NOS') THEN im.quantity
            ELSE 0
        END), 0),
        BOOL_OR(upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) NOT IN ('DOZ', 'DZ', 'DOZEN', 'EA', 'PCS', 'PC', 'UNIT', 'NOS'))
    INTO v_total_cost, v_total_ea_qty, v_has_unverified_uom
    FROM public.inventory_movements im
    LEFT JOIN public.sap_purchase_import_items spi ON spi.movement_id = im.id
    LEFT JOIN public.products prod ON prod.id = im.product_id
    WHERE im.movement_type = 'purchase_inward'
      AND upper(im.sku) = upper(trim(p_sku))
      AND im.total_cost > 0
      AND im.quantity > 0;

    -- Incomplete if unverified pack UOM (e.g. CS/BOX without explicit unit factor) or no purchase inward cost
    IF COALESCE(v_has_unverified_uom, false) OR v_total_ea_qty <= 0 OR v_total_cost <= 0 THEN
        RETURN NULL;
    END IF;

    RETURN ROUND((v_total_cost / v_total_ea_qty)::numeric, 4);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.get_sku_wac_cost(text) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_sku_wac_cost(text) TO authenticated, service_role;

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

    -- 1. Planned Invoice Value vs Actual Delivered Sales (never turns 0 delivered_amount into total_amount)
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

    -- 2. UOM-Aware WAC COGS (P1-11)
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

    -- 3. Authoritative Payments Breakdown (P0-3 & P1-9)
    SELECT
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared') THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared')
                          AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)) THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                          AND pay.recorded_by_role IN ('owner', 'master') AND pay.received_by_worker_id IS NULL THEN pay.amount ELSE 0 END), 0),
        -- Online recorded = all active non-rejected/reversed/cancelled UPI
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                          AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0),
        -- Pending verification UPI (must NOT be in realized collections!)
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                          AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0),
        -- Verified UPI only
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status IN ('cleared', 'collected')
                          AND pay.verification_status = 'verified' THEN pay.amount ELSE 0 END), 0),
        -- Rejected online payments
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'rejected' OR pay.verification_status = 'rejected') THEN pay.amount ELSE 0 END), 0),
        -- Cheques received vs cleared vs pending vs bounced
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'pending' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'bounced' THEN pay.amount ELSE 0 END), 0),
        -- Realized settled money ONLY
        COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0)
    INTO
        v_cash_collected,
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

    -- 4. Current Period Collections vs Prior Outstanding Recoveries (never cross-subtracted!)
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

    -- 5. Unpaid Receivables: Explicit Credit/Udhari vs Unclassified Unpaid Balances (P0-7 & P1-9)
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

    -- 6. Approved Expenses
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

    -- 7. Route Reconciliation Snapshot Totals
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

    -- 8. Authoritative Party Outstanding & Advances (respects incomplete pre-051 historical protection; P0-8)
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
        'worker_held_cash',             v_worker_held_cash,
        'admin_office_collections',     v_admin_office_collections,
        'online_payments_recorded',     v_online_recorded,
        'verified_online_payments',     v_verified_online,
        'upi_pending_verification',     v_upi_pending_verif,
        'rejected_online_payments',     v_rejected_online,
        'upi_collected',                v_verified_online,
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
        -- Alias keys preserved cleanly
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
                p.reconciled_at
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
            GROUP BY p.id, p.picklist_number, p.date, p.route_id, r.name, r.code, p.worker_id, w.name, p.total_amount, p.financial_reconciliation_status, p.cash_discrepancy, p.net_cash_deposit, p.reconciled_at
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
            COALESCE(pdp.pending_cheque_amount, 0) AS pending_cheque_amount,
            COALESCE(pdp.pending_upi_amount, 0) AS pending_upi_amount,
            GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(pdp.settled_collected, 0) - COALESCE(pdp.pending_cheque_amount, 0) - COALESCE(pdp.pending_upi_amount, 0)) AS pending_amount,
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
          AND GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(pdp.settled_collected, 0) - COALESCE(pdp.pending_cheque_amount, 0) - COALESCE(pdp.pending_upi_amount, 0)) > 0.01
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
