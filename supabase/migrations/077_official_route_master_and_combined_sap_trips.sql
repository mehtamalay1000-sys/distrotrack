-- ============================================================================
-- Migration 077: Official Route Master Protection & Combined SAP Trip Handling
-- ============================================================================
-- Updates public.import_sap_picklist_atomic(jsonb) without modifying deployed
-- Migration 076. Prevents future SAP imports (including combined multi-route
-- picklists) from inserting temporary/combined rows into public.routes, while
-- preserving full combined route names in picklists.sap_raw_data for
-- Operational Trips and establishing party route_id only on unambiguous
-- single-route imports.
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.import_sap_picklist_atomic(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid               uuid;
  v_role              text;
  v_picklist_number   text;
  v_idempotency_key   text;
  v_delivery_date     date;
  v_billing_date      date;
  v_route_code        text;
  v_route_name        text;
  v_is_combined_route boolean := false;
  v_worker_id         uuid;
  v_route_id          uuid;
  v_party_route_id    uuid;
  v_token             text;
  v_norm_token        text;
  v_existing_pl       public.picklists%ROWTYPE;
  v_existing_raw      jsonb;
  v_pl_rec            public.picklists%ROWTYPE;
  v_load_item         jsonb;
  v_stop              jsonb;
  v_inv               jsonb;
  v_item              jsonb;
  v_prod_id           uuid;
  v_sku               text;
  v_party_json        jsonb;
  v_party_id          uuid;
  v_party_code        text;
  v_party_name        text;
  v_inv_id            uuid;
  v_existing_inv      public.invoices%ROWTYPE;
  v_inv_item_cnt      int;
  v_del_id            uuid;
  v_del_item_cnt      int;
  v_load_cnt          int := 0;
  v_inv_cnt           int := 0;
  v_del_cnt           int := 0;
  v_seq               int := 0;
BEGIN
  -- Authorization check: Owner / Admin / Master only
  IF current_user <> 'postgres' THEN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
      RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    END IF;
    SELECT role INTO v_role FROM public.profiles WHERE id = v_uid;
    IF COALESCE(v_role, '') NOT IN ('owner', 'admin', 'master') THEN
      RAISE EXCEPTION 'Unauthorized: Admin or Owner role required for SAP import' USING ERRCODE = '42501';
    END IF;
  END IF;

  v_picklist_number := NULLIF(TRIM(COALESCE(p_payload->>'picklist_number', '')), '');
  IF v_picklist_number IS NULL THEN
    RAISE EXCEPTION 'picklist_number is required' USING ERRCODE = '22023';
  END IF;

  v_idempotency_key := NULLIF(TRIM(COALESCE(p_payload->>'idempotency_key', '')), '');

  -- Serialize simultaneous imports of the same picklist number
  PERFORM pg_advisory_xact_lock(hashtext('sap_import:' || v_picklist_number));

  -- Duplicate & idempotent replay check
  SELECT * INTO v_existing_pl
  FROM public.picklists
  WHERE picklist_number = v_picklist_number
  LIMIT 1;

  IF FOUND THEN
    IF v_idempotency_key IS NOT NULL AND v_existing_pl.sap_raw_data IS NOT NULL THEN
      BEGIN
        v_existing_raw := v_existing_pl.sap_raw_data::jsonb;
      EXCEPTION WHEN others THEN
        v_existing_raw := NULL;
      END;
      IF v_existing_raw IS NOT NULL AND (v_existing_raw->>'idempotency_key') = v_idempotency_key THEN
        RETURN jsonb_build_object(
          'success', true,
          'idempotent_replay', true,
          'picklist', to_jsonb(v_existing_pl)
        );
      END IF;
    END IF;

    RAISE EXCEPTION 'DUPLICATE IMPORT BLOCKED: Picklist "%" was already imported on % (status: %).',
      v_picklist_number, v_existing_pl.date, v_existing_pl.status
      USING ERRCODE = '23505';
  END IF;

  v_delivery_date     := (p_payload->>'delivery_date')::date;
  v_billing_date      := COALESCE(NULLIF(TRIM(p_payload->>'billing_date'), '')::date, v_delivery_date);
  v_route_code        := COALESCE(NULLIF(TRIM(p_payload->>'route_code'), ''), 'R-SAP');
  v_route_name        := COALESCE(NULLIF(TRIM(p_payload->>'route_name'), ''), v_route_code);
  v_worker_id         := NULLIF(TRIM(COALESCE(p_payload->>'worker_id', '')), '')::uuid;
  v_is_combined_route := (POSITION(',' IN v_route_code) > 0 OR POSITION(',' IN v_route_name) > 0);

  -- Resolve against existing Route Master WITHOUT inserting ad-hoc or combined rows into public.routes
  v_route_id := NULL;
  IF NOT v_is_combined_route THEN
    -- 1a. Exact active code match first
    SELECT id INTO v_route_id
    FROM public.routes
    WHERE code = v_route_code
      AND status = 'active'
    ORDER BY created_at ASC, id ASC
    LIMIT 1;

    -- 1b. Normalized single-route SAP code match (e.g. 'SANGAMNER_-_1' -> 'SANGAMNER_1', 'VAN_KOTUL_-_1' -> 'KOTUL_1')
    IF v_route_id IS NULL THEN
      v_norm_token := UPPER(TRIM(v_route_code));
      v_norm_token := REGEXP_REPLACE(v_norm_token, '^VAN\s*1?\s*_?\s*', '');
      IF POSITION('/' IN v_norm_token) > 0 THEN
        v_norm_token := SPLIT_PART(v_norm_token, '/', 1);
      END IF;
      v_norm_token := REGEXP_REPLACE(v_norm_token, '[^A-Z0-9]+', '', 'g');
      IF v_norm_token = 'AASHVI' THEN
        v_norm_token := 'AASHVI1';
      END IF;

      IF v_norm_token <> '' THEN
        SELECT id INTO v_route_id
        FROM public.routes
        WHERE status = 'active'
          AND REGEXP_REPLACE(UPPER(code), '[^A-Z0-9]+', '', 'g') = v_norm_token
        ORDER BY (assigned_worker_id IS NOT DISTINCT FROM v_worker_id) DESC, created_at ASC, id ASC
        LIMIT 1;
      END IF;
    END IF;
  ELSE
    -- 2. Combined / multi-route picklist: find primary matching official route for Worker visibility,
    --    never creating a combined row in public.routes.
    FOREACH v_token IN ARRAY STRING_TO_ARRAY(v_route_code, ',')
    LOOP
      v_norm_token := UPPER(TRIM(COALESCE(v_token, '')));
      v_norm_token := REGEXP_REPLACE(v_norm_token, '^VAN\s*1?\s*_?\s*', '');
      IF POSITION('/' IN v_norm_token) > 0 THEN
        v_norm_token := SPLIT_PART(v_norm_token, '/', 1);
      END IF;
      v_norm_token := REGEXP_REPLACE(v_norm_token, '[^A-Z0-9]+', '', 'g');
      IF v_norm_token = 'AASHVI' THEN
        v_norm_token := 'AASHVI1';
      END IF;

      IF v_norm_token <> '' THEN
        SELECT id INTO v_route_id
        FROM public.routes
        WHERE status = 'active'
          AND REGEXP_REPLACE(UPPER(code), '[^A-Z0-9]+', '', 'g') = v_norm_token
        ORDER BY (assigned_worker_id IS NOT DISTINCT FROM v_worker_id) DESC, created_at ASC, id ASC
        LIMIT 1;

        EXIT WHEN v_route_id IS NOT NULL;
      END IF;
    END LOOP;
  END IF;

  -- Only assign parties.route_id when the picklist is an unambiguous single official route
  IF NOT v_is_combined_route AND v_route_id IS NOT NULL THEN
    v_party_route_id := v_route_id;
  ELSE
    v_party_route_id := NULL;
  END IF;

  -- Create Picklist header (preserving full combined routeCode & routeName in sap_raw_data)
  INSERT INTO public.picklists (
    picklist_number,
    date,
    billing_date,
    route_id,
    worker_id,
    status,
    total_amount,
    total_items,
    total_parties,
    notes,
    sap_raw_data
  ) VALUES (
    v_picklist_number,
    v_delivery_date,
    v_billing_date,
    v_route_id,
    v_worker_id,
    'confirmed',
    COALESCE((p_payload->>'total_amount')::numeric, 0),
    COALESCE((p_payload->>'total_items')::numeric, 0),
    COALESCE((p_payload->>'total_parties')::int, 0),
    COALESCE(p_payload->>'notes', 'Imported via SAP PDF'),
    jsonb_build_object(
      'picklistNumber', v_picklist_number,
      'routeCode', v_route_code,
      'routeName', v_route_name,
      'isCombinedRoute', v_is_combined_route,
      'billingDate', v_billing_date,
      'idempotency_key', v_idempotency_key
    )::text
  )
  RETURNING * INTO v_pl_rec;

  -- Persist Page 1 load manifest (strict product UUID validation)
  FOR v_load_item IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload->'load_items', '[]'::jsonb))
  LOOP
    v_sku := UPPER(TRIM(COALESCE(v_load_item->>'sku', '')));
    v_prod_id := NULLIF(TRIM(COALESCE(v_load_item->>'product_id', '')), '')::uuid;

    IF v_prod_id IS NOT NULL THEN
      SELECT id INTO v_prod_id FROM public.products WHERE id = v_prod_id;
    END IF;
    IF v_prod_id IS NULL AND v_sku <> '' THEN
      SELECT id INTO v_prod_id FROM public.products WHERE UPPER(TRIM(sku)) = v_sku LIMIT 1;
    END IF;
    IF v_prod_id IS NULL THEN
      RAISE EXCEPTION 'UNRESOLVED_SKU: Load item SKU "%" has no valid product UUID in public.products', v_sku USING ERRCODE = '23503';
    END IF;

    INSERT INTO public.picklist_load_items (picklist_id, product_id, sku, loaded_quantity)
    VALUES (
      v_pl_rec.id,
      v_prod_id,
      COALESCE(NULLIF(TRIM(v_load_item->>'sku'), ''), v_sku),
      COALESCE((v_load_item->>'loaded_quantity')::numeric, 0)
    )
    ON CONFLICT (picklist_id, product_id) DO UPDATE
      SET loaded_quantity = EXCLUDED.loaded_quantity,
          sku = EXCLUDED.sku;

    v_load_cnt := v_load_cnt + 1;
  END LOOP;

  -- Process each party stop (invoice, invoice_items, picklist_items, delivery, delivery_items)
  FOR v_stop IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload->'stops', '[]'::jsonb))
  LOOP
    v_seq := v_seq + 1;
    v_party_code := NULLIF(TRIM(COALESCE(v_stop->>'party_code', '')), '');
    v_party_name := COALESCE(NULLIF(TRIM(v_stop->>'party_name'), ''), v_party_code);
    IF v_party_code IS NULL THEN
      CONTINUE;
    END IF;

    v_party_json := public.find_or_create_party_by_sap_code(v_party_code, v_party_name, v_party_route_id, NULL);
    v_party_id := NULLIF(TRIM(COALESCE(v_party_json->>'id', '')), '')::uuid;
    IF v_party_id IS NULL THEN
      RAISE EXCEPTION 'Failed to resolve party UUID for SAP code "%"', v_party_code USING ERRCODE = '23503';
    END IF;

    -- Invoice + Invoice Items
    v_inv_id := NULL;
    v_inv := v_stop->'invoice';
    IF v_inv IS NOT NULL AND jsonb_typeof(v_inv) = 'object' THEN
      SELECT * INTO v_existing_inv
      FROM public.invoices
      WHERE invoice_number = TRIM(v_inv->>'invoice_number')
      LIMIT 1;

      IF FOUND THEN
        v_inv_id := v_existing_inv.id;
        IF COALESCE((v_inv->>'net_amount')::numeric, 0) > 0 AND (
          COALESCE(v_existing_inv.net_amount, 0) = 0 OR
          ABS(COALESCE(v_existing_inv.net_amount, 0) - COALESCE((v_inv->>'net_amount')::numeric, 0)) > 0.01
        ) THEN
          UPDATE public.invoices
          SET net_amount = COALESCE((v_inv->>'net_amount')::numeric, 0),
              total_amount = CASE WHEN COALESCE((v_inv->>'total_amount')::numeric, 0) > 0 THEN (v_inv->>'total_amount')::numeric ELSE COALESCE((v_inv->>'net_amount')::numeric, 0) END,
              tax_amount = COALESCE((v_inv->>'tax_amount')::numeric, 0),
              updated_at = now()
          WHERE id = v_inv_id;
        END IF;
      ELSE
        INSERT INTO public.invoices (
          invoice_number, picklist_id, party_id, route_code, sales_rep,
          date, billing_date, gross_amount, discount_amount, taxable_amount,
          tax_amount, cgst_amount, sgst_amount, round_off, total_amount, net_amount,
          status, sap_raw_data
        ) VALUES (
          TRIM(v_inv->>'invoice_number'),
          v_pl_rec.id,
          v_party_id,
          COALESCE(NULLIF(TRIM(v_inv->>'route_code'), ''), v_route_code),
          NULLIF(TRIM(COALESCE(v_inv->>'sales_rep', '')), ''),
          COALESCE(NULLIF(TRIM(v_inv->>'date'), '')::date, v_billing_date),
          COALESCE(NULLIF(TRIM(v_inv->>'billing_date'), '')::date, v_billing_date),
          (v_inv->>'gross_amount')::numeric,
          (v_inv->>'discount_amount')::numeric,
          (v_inv->>'taxable_amount')::numeric,
          COALESCE((v_inv->>'tax_amount')::numeric, 0),
          (v_inv->>'cgst_amount')::numeric,
          (v_inv->>'sgst_amount')::numeric,
          (v_inv->>'round_off')::numeric,
          COALESCE((v_inv->>'total_amount')::numeric, 0),
          COALESCE((v_inv->>'net_amount')::numeric, 0),
          'pending',
          v_inv->>'sap_raw_data'
        )
        RETURNING id INTO v_inv_id;
        v_inv_cnt := v_inv_cnt + 1;
      END IF;

      SELECT COUNT(*) INTO v_inv_item_cnt FROM public.invoice_items WHERE invoice_id = v_inv_id;
      IF v_inv_item_cnt = 0 THEN
        FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(v_inv->'items', '[]'::jsonb))
        LOOP
          v_sku := UPPER(TRIM(COALESCE(v_item->>'sku', '')));
          v_prod_id := NULLIF(TRIM(COALESCE(v_item->>'product_id', '')), '')::uuid;
          IF v_prod_id IS NOT NULL THEN
            SELECT id INTO v_prod_id FROM public.products WHERE id = v_prod_id;
          END IF;
          IF v_prod_id IS NULL AND v_sku <> '' THEN
            SELECT id INTO v_prod_id FROM public.products WHERE UPPER(TRIM(sku)) = v_sku LIMIT 1;
          END IF;
          IF v_prod_id IS NULL THEN
            RAISE EXCEPTION 'UNRESOLVED_SKU: Invoice item SKU "%" on "%" has no valid product UUID', v_sku, (v_inv->>'invoice_number') USING ERRCODE = '23503';
          END IF;

          INSERT INTO public.invoice_items (
            invoice_id, product_id, sku, product_name, quantity, free_quantity, mrp, rate, amount, tax_amount
          ) VALUES (
            v_inv_id,
            v_prod_id,
            v_sku,
            COALESCE(v_item->>'product_name', v_sku),
            COALESCE((v_item->>'quantity')::numeric, 0),
            COALESCE((v_item->>'free_quantity')::numeric, 0),
            COALESCE((v_item->>'mrp')::numeric, 0),
            COALESCE((v_item->>'rate')::numeric, 0),
            COALESCE((v_item->>'amount')::numeric, 0),
            COALESCE((v_item->>'tax_amount')::numeric, 0)
          );
        END LOOP;
      END IF;
    END IF;

    -- Picklist Items
    FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(v_stop->'picklist_items', '[]'::jsonb))
    LOOP
      v_sku := UPPER(TRIM(COALESCE(v_item->>'sku', '')));
      v_prod_id := NULLIF(TRIM(COALESCE(v_item->>'product_id', '')), '')::uuid;
      IF v_prod_id IS NOT NULL THEN
        SELECT id INTO v_prod_id FROM public.products WHERE id = v_prod_id;
      END IF;
      IF v_prod_id IS NULL AND v_sku <> '' THEN
        SELECT id INTO v_prod_id FROM public.products WHERE UPPER(TRIM(sku)) = v_sku LIMIT 1;
      END IF;
      IF v_prod_id IS NULL THEN
        RAISE EXCEPTION 'UNRESOLVED_SKU: Picklist item SKU "%" has no valid product UUID', v_sku USING ERRCODE = '23503';
      END IF;

      INSERT INTO public.picklist_items (
        picklist_id, party_id, product_id, sku, product_name, quantity, free_quantity, rate, amount
      ) VALUES (
        v_pl_rec.id,
        v_party_id,
        v_prod_id,
        v_sku,
        COALESCE(v_item->>'product_name', v_sku),
        COALESCE((v_item->>'quantity')::numeric, 0),
        COALESCE((v_item->>'free_quantity')::numeric, 0),
        COALESCE((v_item->>'rate')::numeric, 0),
        COALESCE((v_item->>'amount')::numeric, 0)
      );
    END LOOP;

    -- Delivery + Delivery Items (with duplicate guard)
    v_del_id := NULL;
    IF v_inv_id IS NOT NULL THEN
      SELECT id INTO v_del_id FROM public.deliveries WHERE invoice_id = v_inv_id LIMIT 1;
    ELSE
      SELECT id INTO v_del_id FROM public.deliveries WHERE picklist_id = v_pl_rec.id AND party_id = v_party_id LIMIT 1;
    END IF;

    IF v_del_id IS NULL THEN
      INSERT INTO public.deliveries (
        picklist_id, party_id, worker_id, invoice_id, status, sequence_order,
        total_amount, delivery_date, notes
      ) VALUES (
        v_pl_rec.id,
        v_party_id,
        v_worker_id,
        v_inv_id,
        'pending',
        v_seq,
        COALESCE((v_stop->>'total_amount')::numeric, 0),
        v_delivery_date,
        'Generated from SAP Picklist ' || v_picklist_number
      )
      RETURNING id INTO v_del_id;
      v_del_cnt := v_del_cnt + 1;
    END IF;

    SELECT COUNT(*) INTO v_del_item_cnt FROM public.delivery_items WHERE delivery_id = v_del_id;
    IF v_del_item_cnt = 0 THEN
      FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(v_stop->'delivery_items', '[]'::jsonb))
      LOOP
        v_sku := UPPER(TRIM(COALESCE(v_item->>'sku', '')));
        v_prod_id := NULLIF(TRIM(COALESCE(v_item->>'product_id', '')), '')::uuid;
        IF v_prod_id IS NOT NULL THEN
          SELECT id INTO v_prod_id FROM public.products WHERE id = v_prod_id;
        END IF;
        IF v_prod_id IS NULL AND v_sku <> '' THEN
          SELECT id INTO v_prod_id FROM public.products WHERE UPPER(TRIM(sku)) = v_sku LIMIT 1;
        END IF;
        IF v_prod_id IS NULL THEN
          RAISE EXCEPTION 'UNRESOLVED_SKU: Delivery item SKU "%" has no valid product UUID', v_sku USING ERRCODE = '23503';
        END IF;

        INSERT INTO public.delivery_items (
          delivery_id, product_id, sku, product_name,
          ordered_qty, delivered_qty, delivered_free_qty,
          returned_qty, returned_free_qty, damaged_qty, damaged_free_qty,
          free_quantity, rate, amount, ordered_amount
        ) VALUES (
          v_del_id,
          v_prod_id,
          v_sku,
          COALESCE(v_item->>'product_name', v_sku),
          COALESCE((v_item->>'ordered_qty')::numeric, 0),
          0, 0, 0, 0, 0, 0,
          COALESCE((v_item->>'free_quantity')::numeric, 0),
          COALESCE((v_item->>'rate')::numeric, 0),
          COALESCE((v_item->>'amount')::numeric, 0),
          COALESCE((v_item->>'ordered_amount')::numeric, 0)
        );
      END LOOP;
    END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'idempotent_replay', false,
    'picklist', to_jsonb(v_pl_rec),
    'load_items_count', v_load_cnt,
    'invoices_created', v_inv_cnt,
    'deliveries_created', v_del_cnt
  );
END;
$$;

REVOKE ALL ON FUNCTION public.import_sap_picklist_atomic(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.import_sap_picklist_atomic(jsonb) TO authenticated, service_role;

COMMIT;
