-- ============================================================================
-- DistroTrack v2 — Migration 057: Public Login Directory RPC
-- ============================================================================
-- Migrations 014 & 016 rightly revoke anon SELECT on pin_users and workers to
-- protect PIN hashes and user PII. This SECURITY DEFINER RPC returns ONLY
-- active non-sensitive login display labels (id, name, role) for /login.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_login_directory(
    p_role TEXT DEFAULT NULL
)
RETURNS TABLE (
    id UUID,
    name TEXT,
    role TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_role text := lower(trim(COALESCE(p_role, '')));
BEGIN
    IF v_role = '' OR v_role = 'owner' THEN
        RETURN QUERY
        SELECT pu.id, pu.name::text, 'owner'::text AS role
        FROM public.pin_users pu
        WHERE pu.status = 'active'
          AND pu.role = 'owner'
        ORDER BY pu.name ASC;
    END IF;

    IF v_role = '' OR v_role = 'worker' THEN
        RETURN QUERY
        SELECT w.id, w.name::text, 'worker'::text AS role
        FROM public.workers w
        WHERE w.status = 'active'
        ORDER BY w.name ASC;
    END IF;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_login_directory(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_login_directory(TEXT) TO anon, authenticated, service_role;
