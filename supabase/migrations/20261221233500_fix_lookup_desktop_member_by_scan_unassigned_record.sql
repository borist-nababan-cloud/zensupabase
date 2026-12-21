-- ==============================================================================
-- Migration: Fix SQLSTATE 55000 ("record v_member is not assigned yet")
-- Date: 2026-12-21
-- Description:
--   Replaces untyped RECORD variables (v_member, v_booking) with explicitly
--   typed scalar variables and a v_member_found boolean flag inside
--   public.lookup_desktop_member_by_scan(TEXT, UUID).
--
--   Previously, when p_query was NULL/empty, failed normalization (e.g.
--   '(NONE)' or invalid text), or when a booking had contact_member_id IS NULL,
--   SELECT ... INTO v_member was skipped and subsequent IF v_member.id IS NULL
--   checks raised SQLSTATE 55000.
--
--   Preserves identical signature, STABLE/SECURITY DEFINER attributes, JSONB
--   response contract, and anon/authenticated/service_role EXECUTE grants.
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.lookup_desktop_member_by_scan(
    p_query TEXT DEFAULT NULL,
    p_booking_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_query TEXT := NULLIF(TRIM(COALESCE(p_query, '')), '');
    v_norm_wa TEXT := NULL;
    v_booking_member_id UUID := NULL;
    v_booking_phone_raw TEXT := NULL;
    v_booking_wa TEXT := NULL;
    v_member_found BOOLEAN := false;
    v_member_id UUID := NULL;
    v_member_code TEXT := NULL;
    v_full_name TEXT := NULL;
    v_phone_wa TEXT := NULL;
    v_email TEXT := NULL;
    v_phone_otentication BOOLEAN := false;
    v_send_bill_wa BOOLEAN := true;
    v_send_bill_email BOOLEAN := true;
    v_loyalty_points INTEGER := 0;
BEGIN
    -- A. Direct query matching (member_code, UUID, email, or normalized WA)
    IF v_query IS NOT NULL THEN
        IF v_query ~* '^ZM-[A-Za-z0-9]+$' THEN
            SELECT
                m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                COALESCE(m.phone_otentication, false),
                COALESCE(m.send_bill_wa, true),
                COALESCE(m.send_bill_email, true),
                COALESCE(m.loyalty_points, 0)
            INTO
                v_member_id, v_member_code, v_full_name, v_phone_wa, v_email,
                v_phone_otentication, v_send_bill_wa, v_send_bill_email, v_loyalty_points
            FROM public.web_members m
            WHERE m.active = true
              AND UPPER(TRIM(m.member_code)) = UPPER(v_query)
            LIMIT 1;
            v_member_found := FOUND;
        ELSIF v_query ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
            SELECT
                m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                COALESCE(m.phone_otentication, false),
                COALESCE(m.send_bill_wa, true),
                COALESCE(m.send_bill_email, true),
                COALESCE(m.loyalty_points, 0)
            INTO
                v_member_id, v_member_code, v_full_name, v_phone_wa, v_email,
                v_phone_otentication, v_send_bill_wa, v_send_bill_email, v_loyalty_points
            FROM public.web_members m
            WHERE m.active = true
              AND m.id = v_query::uuid
            LIMIT 1;
            v_member_found := FOUND;
        ELSIF POSITION('@' IN v_query) > 1 THEN
            SELECT
                m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                COALESCE(m.phone_otentication, false),
                COALESCE(m.send_bill_wa, true),
                COALESCE(m.send_bill_email, true),
                COALESCE(m.loyalty_points, 0)
            INTO
                v_member_id, v_member_code, v_full_name, v_phone_wa, v_email,
                v_phone_otentication, v_send_bill_wa, v_send_bill_email, v_loyalty_points
            FROM public.web_members m
            WHERE m.active = true
              AND LOWER(TRIM(m.email)) = LOWER(v_query)
            ORDER BY m.update_at DESC
            LIMIT 1;
            v_member_found := FOUND;
        ELSE
            v_norm_wa := public.normalize_valid_pos_whatsapp(v_query);
            IF v_norm_wa IS NOT NULL THEN
                SELECT
                    m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                    COALESCE(m.phone_otentication, false),
                    COALESCE(m.send_bill_wa, true),
                    COALESCE(m.send_bill_email, true),
                    COALESCE(m.loyalty_points, 0)
                INTO
                    v_member_id, v_member_code, v_full_name, v_phone_wa, v_email,
                    v_phone_otentication, v_send_bill_wa, v_send_bill_email, v_loyalty_points
                FROM public.web_members m
                WHERE m.active = true
                  AND public.normalize_valid_pos_whatsapp(m.phone_wa) = v_norm_wa
                ORDER BY COALESCE(m.phone_otentication, false) DESC, m.update_at DESC
                LIMIT 1;
                v_member_found := FOUND;
            END IF;
        END IF;
    END IF;

    -- B. Fallback via booking_id if member not matched yet
    IF NOT v_member_found AND p_booking_id IS NOT NULL THEN
        SELECT b.contact_member_id, b.contact_phone_wa
        INTO v_booking_member_id, v_booking_phone_raw
        FROM public.web_bookings b
        WHERE b.id = p_booking_id
        LIMIT 1;

        IF FOUND THEN
            v_booking_wa := public.normalize_valid_pos_whatsapp(v_booking_phone_raw);
            v_norm_wa := COALESCE(v_norm_wa, v_booking_wa);

            IF v_booking_member_id IS NOT NULL THEN
                SELECT
                    m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                    COALESCE(m.phone_otentication, false),
                    COALESCE(m.send_bill_wa, true),
                    COALESCE(m.send_bill_email, true),
                    COALESCE(m.loyalty_points, 0)
                INTO
                    v_member_id, v_member_code, v_full_name, v_phone_wa, v_email,
                    v_phone_otentication, v_send_bill_wa, v_send_bill_email, v_loyalty_points
                FROM public.web_members m
                WHERE m.active = true
                  AND m.id = v_booking_member_id
                LIMIT 1;
                v_member_found := FOUND;
            END IF;

            IF NOT v_member_found AND v_booking_wa IS NOT NULL THEN
                SELECT
                    m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                    COALESCE(m.phone_otentication, false),
                    COALESCE(m.send_bill_wa, true),
                    COALESCE(m.send_bill_email, true),
                    COALESCE(m.loyalty_points, 0)
                INTO
                    v_member_id, v_member_code, v_full_name, v_phone_wa, v_email,
                    v_phone_otentication, v_send_bill_wa, v_send_bill_email, v_loyalty_points
                FROM public.web_members m
                WHERE m.active = true
                  AND public.normalize_valid_pos_whatsapp(m.phone_wa) = v_booking_wa
                ORDER BY COALESCE(m.phone_otentication, false) DESC, m.update_at DESC
                LIMIT 1;
                v_member_found := FOUND;
            END IF;
        END IF;
    END IF;

    IF v_member_found AND v_member_id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'found', true,
            'member_id', v_member_id,
            'member_code', COALESCE(v_member_code, ''),
            'full_name', COALESCE(v_full_name, ''),
            'phone_wa', COALESCE(v_phone_wa, ''),
            'email', COALESCE(v_email, ''),
            'phone_otentication', COALESCE(v_phone_otentication, false),
            'send_bill_wa', COALESCE(v_send_bill_wa, true),
            'send_bill_email', COALESCE(v_send_bill_email, true),
            'loyalty_points', COALESCE(v_loyalty_points, 0),
            'normalized_wa', COALESCE(public.normalize_valid_pos_whatsapp(v_phone_wa), v_norm_wa, '')
        );
    END IF;

    RETURN jsonb_build_object(
        'found', false,
        'normalized_wa', COALESCE(v_norm_wa, '')
    );
END;
$$;

REVOKE ALL ON FUNCTION public.lookup_desktop_member_by_scan(TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.lookup_desktop_member_by_scan(TEXT, UUID) TO anon, authenticated, service_role;
