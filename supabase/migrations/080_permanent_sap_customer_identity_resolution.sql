-- ============================================================================
-- Migration 080: Permanent SAP Customer Identity Resolution & Pre-Import Check
-- ============================================================================
-- Fixes find_or_create_party_by_sap_code so validated SAP numeric/C/S codes
-- resolve across normalized equivalents (e.g. 727275 & C000727275) using BOTH
-- normalized SAP code AND _party_names_compatible() before raising a conflict.
-- Preserves Migration 068 identity protections, never matches by name alone,
-- never guesses conflicting names, and adds read-only pre-import validation RPC
-- public.validate_sap_parties_for_import(jsonb).
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.find_or_create_party_by_sap_code(
  p_code text,
  p_name text,
  p_route_id uuid DEFAULT NULL::uuid,
  p_city text DEFAULT NULL::text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $_$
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
  v_dep_compat_count integer := 0;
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

  -- 1. Non-SAP format codes: strict exact-code + name compatibility check
  IF NOT v_is_sap_format THEN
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
      RETURN to_jsonb(v_exact);
    END IF;
  END IF;

  -- 2. Validated SAP numeric/C/S codes: evaluate all normalized-code candidates
  --    requiring BOTH normalized code AND _party_names_compatible()
  IF v_is_sap_format THEN
    SELECT COUNT(*) INTO v_any_existing_count
    FROM public.parties pt
    WHERE public.normalize_party_code(pt.code) = v_norm_code;

    IF v_is_unknown_name AND v_any_existing_count > 0 THEN
      RAISE EXCEPTION 'Ambiguous customer identity for SAP code %: cannot match existing customer(s) under normalized code % without a valid customer name.',
        v_trimmed_code, v_norm_code
        USING ERRCODE = 'P0001';
    END IF;

    IF NOT v_is_unknown_name AND v_any_existing_count > 0 THEN
      -- Fail closed if multiple compatible records under this normalized code already have financial/operational history
      SELECT COUNT(*) INTO v_dep_compat_count
      FROM public.parties pt
      WHERE public.normalize_party_code(pt.code) = v_norm_code
        AND public._party_names_compatible(pt.name, v_trimmed_name)
        AND (COALESCE(pt.outstanding_amount, 0) <> 0
          OR EXISTS (SELECT 1 FROM public.invoices i WHERE i.party_id = pt.id)
          OR EXISTS (SELECT 1 FROM public.payments pay WHERE pay.party_id = pt.id)
          OR EXISTS (SELECT 1 FROM public.deliveries d WHERE d.party_id = pt.id)
          OR EXISTS (SELECT 1 FROM public.party_financial_ledger l WHERE l.party_id = pt.id));

      IF v_dep_compat_count > 1 THEN
        RAISE EXCEPTION 'Ambiguous customer identity for SAP code %: % compatible customer records under normalized code % have separate financial/operational history. Manual review required.',
          v_trimmed_code, v_dep_compat_count, v_norm_code
          USING ERRCODE = 'P0001';
      END IF;

      SELECT pt.* INTO v_party
      FROM public.parties pt
      WHERE public.normalize_party_code(pt.code) = v_norm_code
        AND public._party_names_compatible(pt.name, v_trimmed_name)
      ORDER BY
        -- Preserve records with existing financial or operational history first (never split balances)
        (CASE WHEN COALESCE(pt.outstanding_amount, 0) <> 0
                OR EXISTS (SELECT 1 FROM public.invoices i WHERE i.party_id = pt.id)
                OR EXISTS (SELECT 1 FROM public.payments pay WHERE pay.party_id = pt.id)
                OR EXISTS (SELECT 1 FROM public.deliveries d WHERE d.party_id = pt.id)
                OR EXISTS (SELECT 1 FROM public.party_financial_ledger l WHERE l.party_id = pt.id)
              THEN 0 ELSE 1 END) ASC,
        -- Prefer exact normalized name match over truncated prefix match
        (CASE WHEN upper(regexp_replace(pt.name, '[^A-Z0-9]+', '', 'gi')) = v_norm_name THEN 0 ELSE 1 END) ASC,
        -- Prefer canonical C000-padded SAP code, then exact code, then oldest UUID (invariant to input padding)
        (CASE WHEN upper(trim(pt.code)) ~ '^C0*[0-9]+$' THEN 0 ELSE 1 END) ASC,
        (CASE WHEN upper(trim(pt.code)) = v_clean_code THEN 0 ELSE 1 END) ASC,
        pt.created_at ASC,
        pt.id ASC
      LIMIT 1;

      IF FOUND THEN
        -- Enrich missing route_id / city on the matched party when unambiguous
        IF (v_party.route_id IS NULL AND p_route_id IS NOT NULL)
           OR (NULLIF(trim(COALESCE(v_party.city, '')), '') IS NULL AND NULLIF(trim(COALESCE(p_city, '')), '') IS NOT NULL) THEN
          UPDATE public.parties
          SET route_id = COALESCE(route_id, p_route_id),
              city = COALESCE(NULLIF(trim(COALESCE(city, '')), ''), NULLIF(trim(COALESCE(p_city, '')), '')),
              updated_at = now()
          WHERE id = v_party.id
          RETURNING * INTO v_party;
        END IF;
        RETURN to_jsonb(v_party);
      END IF;

      -- Existing parties under this normalized code all belong to conflicting customer names
      SELECT pt.* INTO v_exact
      FROM public.parties pt
      WHERE public.normalize_party_code(pt.code) = v_norm_code
      ORDER BY (CASE WHEN upper(trim(pt.code)) = v_clean_code THEN 0 ELSE 1 END) ASC, pt.created_at ASC, pt.id ASC
      LIMIT 1;

      RAISE EXCEPTION 'Customer identity conflict for SAP code %: existing customer "%" conflicts with supplied customer "%".',
        v_trimmed_code, v_exact.name, v_trimmed_name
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
$_$;

REVOKE ALL ON FUNCTION public.find_or_create_party_by_sap_code(text, text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.find_or_create_party_by_sap_code(text, text, uuid, text) TO authenticated, service_role;

-- Read-only pre-import customer identity validation RPC for Import Preview
CREATE OR REPLACE FUNCTION public.validate_sap_parties_for_import(p_parties jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $_$
DECLARE
  v_item jsonb;
  v_trimmed_code text;
  v_clean_code text;
  v_norm_code text;
  v_trimmed_name text;
  v_norm_name text;
  v_is_unknown_name boolean;
  v_is_sap_format boolean;
  v_any_existing_count integer;
  v_dep_compat_count integer;
  v_party public.parties%ROWTYPE;
  v_conflict public.parties%ROWTYPE;
  v_results jsonb := '[]'::jsonb;
BEGIN
  IF auth.role() <> 'service_role' THEN
    IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
      RAISE EXCEPTION 'Unauthorized: Only Owner or Master may validate SAP parties.' USING ERRCODE = '42501';
    END IF;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(p_parties, '[]'::jsonb))
  LOOP
    v_trimmed_code := trim(COALESCE(v_item->>'party_code', ''));
    v_trimmed_name := trim(COALESCE(v_item->>'party_name', ''));
    v_clean_code := upper(v_trimmed_code);
    v_is_sap_format := (v_clean_code ~ '^[CS]?0*[0-9]+$');
    v_norm_code := public.normalize_party_code(v_trimmed_code);
    v_norm_name := upper(regexp_replace(v_trimmed_name, '[^A-Z0-9]+', '', 'gi'));
    v_is_unknown_name := (v_norm_name = '' OR v_norm_name IN ('UNKNOWN', 'UNKNOWNCUSTOMER'));

    IF v_trimmed_code = '' THEN
      v_results := v_results || jsonb_build_object(
        'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
        'status', 'conflict', 'reason', 'Party code is missing.'
      );
      CONTINUE;
    END IF;

    IF v_is_sap_format THEN
      SELECT COUNT(*) INTO v_any_existing_count
      FROM public.parties pt WHERE public.normalize_party_code(pt.code) = v_norm_code;

      IF v_any_existing_count = 0 THEN
        v_results := v_results || jsonb_build_object(
          'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
          'status', 'new_party', 'reason', 'New SAP customer will be created on import.'
        );
      ELSIF v_is_unknown_name THEN
        SELECT pt.* INTO v_conflict FROM public.parties pt
        WHERE public.normalize_party_code(pt.code) = v_norm_code LIMIT 1;
        v_results := v_results || jsonb_build_object(
          'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
          'status', 'ambiguous', 'db_code', v_conflict.code, 'db_name', v_conflict.name,
          'reason', format('Ambiguous customer identity for SAP code %s: missing name while existing customer is "%s".', v_trimmed_code, v_conflict.name)
        );
      ELSE
        SELECT COUNT(*) INTO v_dep_compat_count
        FROM public.parties pt
        WHERE public.normalize_party_code(pt.code) = v_norm_code
          AND public._party_names_compatible(pt.name, v_trimmed_name)
          AND (COALESCE(pt.outstanding_amount, 0) <> 0
            OR EXISTS (SELECT 1 FROM public.invoices i WHERE i.party_id = pt.id)
            OR EXISTS (SELECT 1 FROM public.payments pay WHERE pay.party_id = pt.id)
            OR EXISTS (SELECT 1 FROM public.deliveries d WHERE d.party_id = pt.id)
            OR EXISTS (SELECT 1 FROM public.party_financial_ledger l WHERE l.party_id = pt.id));

        IF v_dep_compat_count > 1 THEN
          SELECT pt.* INTO v_conflict FROM public.parties pt
          WHERE public.normalize_party_code(pt.code) = v_norm_code
            AND public._party_names_compatible(pt.name, v_trimmed_name)
          ORDER BY pt.created_at ASC, pt.id ASC LIMIT 1;
          v_results := v_results || jsonb_build_object(
            'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
            'status', 'ambiguous', 'db_code', v_conflict.code, 'db_name', v_conflict.name,
            'reason', format('Ambiguous customer identity for SAP code %s: %s compatible records under normalized code %s have separate financial history. Manual review required.', v_trimmed_code, v_dep_compat_count, v_norm_code)
          );
          CONTINUE;
        END IF;

        SELECT pt.* INTO v_party
        FROM public.parties pt
        WHERE public.normalize_party_code(pt.code) = v_norm_code
          AND public._party_names_compatible(pt.name, v_trimmed_name)
        ORDER BY
          -- Preserve records with existing financial or operational history first (never split balances)
          (CASE WHEN COALESCE(pt.outstanding_amount, 0) <> 0
                  OR EXISTS (SELECT 1 FROM public.invoices i WHERE i.party_id = pt.id)
                  OR EXISTS (SELECT 1 FROM public.payments pay WHERE pay.party_id = pt.id)
                  OR EXISTS (SELECT 1 FROM public.deliveries d WHERE d.party_id = pt.id)
                  OR EXISTS (SELECT 1 FROM public.party_financial_ledger l WHERE l.party_id = pt.id)
                THEN 0 ELSE 1 END) ASC,
          (CASE WHEN upper(regexp_replace(pt.name, '[^A-Z0-9]+', '', 'gi')) = v_norm_name THEN 0 ELSE 1 END) ASC,
          (CASE WHEN upper(trim(pt.code)) ~ '^C0*[0-9]+$' THEN 0 ELSE 1 END) ASC,
          (CASE WHEN upper(trim(pt.code)) = v_clean_code THEN 0 ELSE 1 END) ASC,
          pt.created_at ASC,
          pt.id ASC
        LIMIT 1;

        IF FOUND THEN
          v_results := v_results || jsonb_build_object(
            'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
            'status', 'matched', 'resolved_party_id', v_party.id,
            'db_code', v_party.code, 'db_name', v_party.name
          );
        ELSE
          SELECT pt.* INTO v_conflict FROM public.parties pt
          WHERE public.normalize_party_code(pt.code) = v_norm_code
          ORDER BY (CASE WHEN upper(trim(pt.code)) = v_clean_code THEN 0 ELSE 1 END) ASC, pt.created_at ASC, pt.id ASC
          LIMIT 1;
          v_results := v_results || jsonb_build_object(
            'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
            'status', 'conflict', 'db_code', v_conflict.code, 'db_name', v_conflict.name,
            'reason', format('Customer identity conflict for SAP code %s: existing customer "%s" (%s) conflicts with supplied customer "%s".', v_trimmed_code, v_conflict.name, v_conflict.code, v_trimmed_name)
          );
        END IF;
      END IF;
    ELSE
      SELECT pt.* INTO v_party FROM public.parties pt
      WHERE upper(trim(pt.code)) = v_clean_code ORDER BY pt.created_at ASC, pt.id ASC LIMIT 1;
      IF NOT FOUND THEN
        v_results := v_results || jsonb_build_object(
          'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
          'status', 'new_party', 'reason', 'New customer will be created on import.'
        );
      ELSIF v_is_unknown_name OR NOT public._party_names_compatible(v_party.name, v_trimmed_name) THEN
        v_results := v_results || jsonb_build_object(
          'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
          'status', 'conflict', 'db_code', v_party.code, 'db_name', v_party.name,
          'reason', format('Customer identity conflict for code %s: existing "%s" conflicts with "%s".', v_trimmed_code, v_party.name, v_trimmed_name)
        );
      ELSE
        v_results := v_results || jsonb_build_object(
          'party_code', v_trimmed_code, 'party_name', v_trimmed_name,
          'status', 'matched', 'resolved_party_id', v_party.id,
          'db_code', v_party.code, 'db_name', v_party.name
        );
      END IF;
    END IF;
  END LOOP;

  RETURN v_results;
END;
$_$;

REVOKE ALL ON FUNCTION public.validate_sap_parties_for_import(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.validate_sap_parties_for_import(jsonb) TO authenticated, service_role;

COMMIT;
