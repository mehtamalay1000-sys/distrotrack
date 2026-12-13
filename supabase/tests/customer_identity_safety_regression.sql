-- ============================================================================
-- Customer Identity Safety Regression Suite (Migration 068)
-- Compatible with both restored production data and staging (BEGIN ... ROLLBACK).
-- ============================================================================
BEGIN;

CREATE TEMP TABLE _cis_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _cis_results TO authenticated, service_role;

DO $$
DECLARE
    v_admin_uid uuid;
    v_res jsonb;
    v_divate_id uuid;
    v_mumbai_id uuid;
    v_tamboli_id uuid;
    v_pethkar_id uuid;
    v_aniket_canon_id uuid;
    v_divate_out numeric(12, 2);
    v_mumbai_out numeric(12, 2);
    v_tamboli_out numeric(12, 2);
    v_pethkar_out numeric(12, 2);
    v_aniket_code_c text := 'C000727813';
    v_aniket_code_n text := '727813';
    v_conflict_code text := '727332';
    v_conflict_code_c text := 'C000727332';
    v_conflict_code_0 text := '000727332';
    v_tamboli_code text;
    v_mode text := 'production_data';
BEGIN
    SELECT id INTO v_admin_uid
    FROM public.profiles
    WHERE role IN ('owner', 'master')
    ORDER BY created_at
    LIMIT 1;
    IF v_admin_uid IS NULL THEN
        RAISE EXCEPTION 'Need at least 1 owner/master profile';
    END IF;

    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    -- Check if production-baseline parties exist; if not (e.g. staging), seed isolated rollback-only fixtures
    SELECT p.id INTO v_divate_id FROM public.parties p WHERE p.name ILIKE '%DIVATE SUPER MARKET%' ORDER BY p.outstanding_amount DESC, p.created_at LIMIT 1;
    SELECT p.id INTO v_mumbai_id FROM public.parties p WHERE p.name ILIKE '%MUMBAI FARSAN%' ORDER BY p.created_at LIMIT 1;
    SELECT p.id INTO v_tamboli_id FROM public.parties p WHERE p.name ILIKE '%TAMBOLI TRADERS%' ORDER BY p.outstanding_amount DESC, p.created_at LIMIT 1;
    SELECT p.id INTO v_pethkar_id FROM public.parties p WHERE p.name ILIKE '%PETHKAR%' ORDER BY p.created_at LIMIT 1;

    IF v_divate_id IS NULL OR v_mumbai_id IS NULL OR v_tamboli_id IS NULL OR v_pethkar_id IS NULL THEN
        v_mode := 'isolated_staging_fixtures';
        v_conflict_code := (9000000 + floor(random() * 299999))::int::text;
        v_conflict_code_c := 'C000' || v_conflict_code;
        v_conflict_code_0 := '000' || v_conflict_code;
        v_aniket_code_n := (9300000 + floor(random() * 299999))::int::text;
        v_aniket_code_c := 'C000' || v_aniket_code_n;
        v_tamboli_code := (9600000 + floor(random() * 299999))::int::text;

        v_divate_id := gen_random_uuid();
        v_mumbai_id := gen_random_uuid();
        v_tamboli_id := gen_random_uuid();
        v_pethkar_id := gen_random_uuid();

        INSERT INTO public.parties (id, code, name, opening_balance, outstanding_amount, status)
        VALUES
            (v_divate_id,  v_conflict_code,          'DIVATE SUPER MARKET PVT LTD', 22258, 22258, 'active'),
            (v_mumbai_id,  v_conflict_code_c,        'MUMBAI FARSAN',               0,     0,     'active'),
            (v_tamboli_id, v_tamboli_code,           'TAMBOLI TRADERS',             1730,  1730,  'active'),
            (v_pethkar_id, 'C000' || v_tamboli_code, 'N.S. PETHKAR',                0,     0,     'active'),
            (gen_random_uuid(), v_aniket_code_c,     'ANIKET KIRANA',               0,     0,     'active'),
            (gen_random_uuid(), v_aniket_code_n,     'ANIKET KIRANA',               0,     0,     'active');
    END IF;

    -- TEST 1: DIVATE SUPER MARKET retains ₹22,258 and MUMBAI FARSAN retains ₹0
    WITH summary AS (
        SELECT * FROM jsonb_to_recordset(public.get_parties_outstanding_summary()) AS s(
            party_id uuid,
            cached_outstanding numeric(12, 2),
            effective_outstanding numeric(12, 2),
            pending_upi_amount numeric(12, 2),
            pending_cheque_amount numeric(12, 2),
            pending_cash_approval_amount numeric(12, 2),
            has_incomplete_ledger boolean
        )
    )
    SELECT s.party_id, s.effective_outstanding INTO v_divate_id, v_divate_out
    FROM summary s
    JOIN public.parties p ON p.id = s.party_id
    WHERE p.id = v_divate_id;

    WITH summary AS (
        SELECT * FROM jsonb_to_recordset(public.get_parties_outstanding_summary()) AS s(
            party_id uuid,
            cached_outstanding numeric(12, 2),
            effective_outstanding numeric(12, 2),
            pending_upi_amount numeric(12, 2),
            pending_cheque_amount numeric(12, 2),
            pending_cash_approval_amount numeric(12, 2),
            has_incomplete_ledger boolean
        )
    )
    SELECT s.party_id, s.effective_outstanding INTO v_mumbai_id, v_mumbai_out
    FROM summary s
    JOIN public.parties p ON p.id = s.party_id
    WHERE p.id = v_mumbai_id;

    IF v_divate_out = 22258 AND v_mumbai_out = 0 AND v_divate_id IS DISTINCT FROM v_mumbai_id THEN
        INSERT INTO _cis_results VALUES (1, 'DIVATE SUPER MARKET ₹22,258 & MUMBAI FARSAN ₹0 preserved separately', 'PASS', format('mode=%s, divate=%s, mumbai=%s', v_mode, v_divate_out, v_mumbai_out));
    ELSE
        INSERT INTO _cis_results VALUES (1, 'DIVATE SUPER MARKET ₹22,258 & MUMBAI FARSAN ₹0 preserved separately', 'FAIL', format('mode=%s, divate=%s, mumbai=%s', v_mode, v_divate_out, v_mumbai_out));
    END IF;

    -- TEST 2: TAMBOLI TRADERS ₹1,730 & N.S. PETHKAR does not inherit Tamboli Traders outstanding
    WITH summary AS (
        SELECT * FROM jsonb_to_recordset(public.get_parties_outstanding_summary()) AS s(
            party_id uuid,
            cached_outstanding numeric(12, 2),
            effective_outstanding numeric(12, 2),
            pending_upi_amount numeric(12, 2),
            pending_cheque_amount numeric(12, 2),
            pending_cash_approval_amount numeric(12, 2),
            has_incomplete_ledger boolean
        )
    )
    SELECT s.effective_outstanding INTO v_tamboli_out
    FROM summary s
    WHERE s.party_id = v_tamboli_id;

    WITH summary AS (
        SELECT * FROM jsonb_to_recordset(public.get_parties_outstanding_summary()) AS s(
            party_id uuid,
            cached_outstanding numeric(12, 2),
            effective_outstanding numeric(12, 2),
            pending_upi_amount numeric(12, 2),
            pending_cheque_amount numeric(12, 2),
            pending_cash_approval_amount numeric(12, 2),
            has_incomplete_ledger boolean
        )
    )
    SELECT s.effective_outstanding INTO v_pethkar_out
    FROM summary s
    WHERE s.party_id = v_pethkar_id;

    IF v_tamboli_out = 1730 AND COALESCE(v_pethkar_out, 0) <> 1730 AND v_tamboli_id IS DISTINCT FROM v_pethkar_id THEN
        INSERT INTO _cis_results VALUES (2, 'TAMBOLI TRADERS ₹1,730 & N.S. PETHKAR isolated', 'PASS', format('tamboli=%s, pethkar=%s', v_tamboli_out, v_pethkar_out));
    ELSE
        INSERT INTO _cis_results VALUES (2, 'TAMBOLI TRADERS ₹1,730 & N.S. PETHKAR isolated', 'FAIL', format('tamboli=%s, pethkar=%s', v_tamboli_out, v_pethkar_out));
    END IF;

    -- TEST 3: ANIKET KIRANA genuine duplicate codes resolve to same canonical identity
    v_res := public.find_or_create_party_by_sap_code(v_aniket_code_c, 'ANIKET KIRANA');
    v_aniket_canon_id := (v_res->>'id')::uuid;
    v_res := public.find_or_create_party_by_sap_code(v_aniket_code_n, 'ANIKET KIRANA');

    IF (v_res->>'id')::uuid = v_aniket_canon_id AND v_aniket_canon_id IS NOT NULL THEN
        INSERT INTO _cis_results VALUES (3, 'ANIKET KIRANA duplicate SAP codes consolidate cleanly', 'PASS', 'canonical_id=' || v_aniket_canon_id::text);
    ELSE
        INSERT INTO _cis_results VALUES (3, 'ANIKET KIRANA duplicate SAP codes consolidate cleanly', 'FAIL', format('id1=%s id2=%s', v_aniket_canon_id, v_res->>'id'));
    END IF;

    -- TEST 4: 727332+Divate resolves Divate, C000727332+Mumbai Farsan resolves Mumbai Farsan, and C000727332+Divate is rejected
    BEGIN
        v_res := public.find_or_create_party_by_sap_code(v_conflict_code, 'DIVATE SUPER MARKET PVT LTD');
        IF (v_res->>'id')::uuid IS DISTINCT FROM v_divate_id THEN
            INSERT INTO _cis_results VALUES (4, 'Conflicting SAP codes resolve exact identities & reject cross-name collision', 'FAIL', '727332+Divate resolved to ' || COALESCE(v_res->>'id', 'NULL'));
        ELSE
            v_res := public.find_or_create_party_by_sap_code(v_conflict_code_c, 'MUMBAI FARSAN');
            IF (v_res->>'id')::uuid IS DISTINCT FROM v_mumbai_id THEN
                INSERT INTO _cis_results VALUES (4, 'Conflicting SAP codes resolve exact identities & reject cross-name collision', 'FAIL', 'C000727332+Mumbai Farsan resolved to ' || COALESCE(v_res->>'id', 'NULL'));
            ELSE
                BEGIN
                    PERFORM public.find_or_create_party_by_sap_code(v_conflict_code_c, 'DIVATE SUPER MARKET PVT LTD');
                    INSERT INTO _cis_results VALUES (4, 'Conflicting SAP codes resolve exact identities & reject cross-name collision', 'FAIL', 'C000727332+Divate was NOT rejected');
                EXCEPTION WHEN OTHERS THEN
                    INSERT INTO _cis_results VALUES (4, 'Conflicting SAP codes resolve exact identities & reject cross-name collision', 'PASS', format('divate=%s, mumbai=%s, cross_rejected=%s', v_divate_id, v_mumbai_id, SQLERRM));
                END;
            END IF;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _cis_results VALUES (4, 'Conflicting SAP codes resolve exact identities & reject cross-name collision', 'FAIL', SQLERRM);
    END;

    -- TEST 5: Unknown Customer must NOT automatically inherit another customer identity
    BEGIN
        PERFORM public.find_or_create_party_by_sap_code(v_conflict_code, 'Unknown Customer');
        INSERT INTO _cis_results VALUES (5, 'Unknown Customer rejected instead of inheriting existing identity', 'FAIL', 'Unknown Customer was allowed to match ' || v_conflict_code);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _cis_results VALUES (5, 'Unknown Customer rejected instead of inheriting existing identity', 'PASS', SQLERRM);
    END;

    -- TEST 6: Exact code exists with conflicting customer name -> flags identity conflict instead of silent assignment
    BEGIN
        PERFORM public.find_or_create_party_by_sap_code(v_aniket_code_c, 'COMPLETELY DIFFERENT STORE');
        INSERT INTO _cis_results VALUES (6, 'Exact code with conflicting name flags identity conflict', 'FAIL', 'Conflicting name was silently accepted');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _cis_results VALUES (6, 'Exact code with conflicting name flags identity conflict', 'PASS', SQLERRM);
    END;

    -- TEST 7: Normalized code exists with conflicting customer name -> reports ambiguous identity
    BEGIN
        PERFORM public.find_or_create_party_by_sap_code(v_conflict_code_0, 'BRAND NEW UNRELATED SHOP');
        INSERT INTO _cis_results VALUES (7, 'Ambiguous normalized SAP code with unrelated name rejected', 'FAIL', 'Unrelated name was silently accepted');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _cis_results VALUES (7, 'Ambiguous normalized SAP code with unrelated name rejected', 'PASS', SQLERRM);
    END;
END $$;

SELECT test_num, scenario, status, details FROM _cis_results ORDER BY test_num;

ROLLBACK;
