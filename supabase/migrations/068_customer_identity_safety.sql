-- ============================================================================
-- Migration 068: Customer Identity Safety (Conflicting SAP Code Protection)
-- ============================================================================
-- Preserves migrations 065-067.
-- Fixes find_or_create_party_by_sap_code so conflicting customer names under
-- the same normalized SAP code (e.g., 727332: Mumbai Farsan vs Divate Super
-- Market) are NEVER silently merged or resolved via ORDER BY LIMIT 1.
-- ============================================================================

CREATE OR REPLACE FUNCTION public._party_names_compatible(
    p_existing_name TEXT,
    p_supplied_name TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_a text := upper(regexp_replace(trim(COALESCE(p_existing_name, '')), '[^A-Z0-9]+', '', 'gi'));
    v_b text := upper(regexp_replace(trim(COALESCE(p_supplied_name, '')), '[^A-Z0-9]+', '', 'gi'));
BEGIN
    IF v_a = '' OR v_b = '' THEN
        RETURN false;
    END IF;

    IF v_a IN ('UNKNOWN', 'UNKNOWNCUSTOMER') OR v_b IN ('UNKNOWN', 'UNKNOWNCUSTOMER') THEN
        RETURN false;
    END IF;

    IF v_a = v_b THEN
        RETURN true;
    END IF;

    -- Allow clear legal-suffix truncation (e.g. "DIVATE SUPER MARKET" vs "DIVATE SUPER MARKET PVT LTD")
    IF length(v_a) >= 8 AND length(v_b) >= 8 AND (v_a LIKE v_b || '%' OR v_b LIKE v_a || '%') THEN
        RETURN true;
    END IF;

    RETURN false;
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
    v_trimmed_name text;
    v_norm_name text;
    v_is_unknown_name boolean := false;
    v_is_sap_format boolean := false;
    v_party public.parties%ROWTYPE;
    v_exact public.parties%ROWTYPE;
    v_any_existing_count integer := 0;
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

    v_trimmed_name := trim(COALESCE(p_name, ''));
    v_norm_name := upper(regexp_replace(v_trimmed_name, '[^A-Z0-9]+', '', 'gi'));
    v_is_unknown_name := (v_norm_name = '' OR v_norm_name IN ('UNKNOWN', 'UNKNOWNCUSTOMER'));

    -- Serialize concurrent upserts for the same canonical customer code
    PERFORM pg_advisory_xact_lock(hashtext('party_sap:' || v_norm_code));

    -- 1. Check exact code match first for identity conflicts
    SELECT pt.* INTO v_exact
    FROM public.parties pt
    WHERE upper(trim(pt.code)) = v_clean_code
    ORDER BY pt.created_at ASC, pt.id ASC
    LIMIT 1;

    IF FOUND THEN
        IF v_is_unknown_name THEN
            RAISE EXCEPTION 'Customer identity conflict for SAP code %: supplied name "%" is missing/unknown while existing customer is "%".',
                v_trimmed_code, COALESCE(NULLIF(v_trimmed_name, ''), '<empty>'), v_exact.name
                USING ERRCODE = 'P0001';
        END IF;

        IF NOT public._party_names_compatible(v_exact.name, v_trimmed_name) THEN
            RAISE EXCEPTION 'Customer identity conflict for SAP code %: existing customer "%" conflicts with supplied customer "%".',
                v_trimmed_code, v_exact.name, v_trimmed_name
                USING ERRCODE = 'P0001';
        END IF;

        -- For non-SAP format codes, return the compatible exact-code match directly
        IF NOT v_is_sap_format THEN
            RETURN to_jsonb(v_exact);
        END IF;
    END IF;

    -- 2. For validated SAP numeric/C/S codes, resolve equivalent code formats ONLY when customer name is compatible
    --    (Consolidates genuine same-name duplicates like C000727813 & 727813 -> canonical C000727813)
    IF v_is_sap_format THEN
        SELECT COUNT(*) INTO v_any_existing_count
        FROM public.parties pt
        WHERE public.normalize_party_code(pt.code) = v_norm_code;

        IF v_is_unknown_name AND v_any_existing_count > 0 THEN
            RAISE EXCEPTION 'Ambiguous customer identity for SAP code %: cannot match existing customer(s) under normalized code % without a valid customer name.',
                v_trimmed_code, v_norm_code
                USING ERRCODE = 'P0001';
        END IF;

        IF NOT v_is_unknown_name THEN
            SELECT pt.* INTO v_party
            FROM public.parties pt
            WHERE public.normalize_party_code(pt.code) = v_norm_code
              AND public._party_names_compatible(pt.name, v_trimmed_name)
            ORDER BY
                (CASE WHEN upper(trim(pt.code)) ~ '^C0*[0-9]+$' THEN 0 ELSE 1 END) ASC,
                (CASE WHEN EXISTS (SELECT 1 FROM public.deliveries d WHERE d.party_id = pt.id) THEN 0 ELSE 1 END) ASC,
                pt.created_at ASC,
                pt.id ASC
            LIMIT 1;

            IF FOUND THEN
                RETURN to_jsonb(v_party);
            END IF;
        END IF;

        -- Existing parties under this normalized code all belong to conflicting customer names
        IF v_any_existing_count > 0 THEN
            RAISE EXCEPTION 'Ambiguous customer identity for SAP code %: existing customer(s) under normalized code % do not match supplied customer "%".',
                v_trimmed_code, v_norm_code, COALESCE(NULLIF(v_trimmed_name, ''), '<empty>')
                USING ERRCODE = 'P0001';
        END IF;
    END IF;

    -- 3. Brand new customer code with no existing conflicts
    INSERT INTO public.parties (
        code, name, route_id, city, outstanding_amount, status
    ) VALUES (
        v_trimmed_code,
        COALESCE(NULLIF(v_trimmed_name, ''), v_trimmed_code),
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
