-- ==============================================================================
-- Migration: Desktop POS Payment Member Lookup, Booking Completion & Bill Logs
-- Date: 2026-12-06
-- Description:
--   1. Creates `public.web_digital_bill_logs` to audit WhatsApp/Email digital bill
--      dispatches and enforce idempotency (max 1 SENT log per id_payment+channel).
--   2. Creates `public.lookup_desktop_member_by_scan(p_query, p_booking_id)` RPC
--      supporting member_code (ZM-...), member UUID, email, and normalized
--      WhatsApp numbers (Indonesian 08... + International E.164 +...), plus fallback
--      to `web_bookings.contact_member_id` / `contact_phone_wa`.
--   3. Creates `public.mark_desktop_booking_completed(p_booking_id, p_kode_outlet)`
--      RPC to mark a booking `COMPLETED` when paid in ZenSystem POS.
-- ==============================================================================

-- 1. Digital Bill Dispatch Logs (WhatsApp now, Email later)
CREATE TABLE IF NOT EXISTS public.web_digital_bill_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    id_payment TEXT NOT NULL,
    kode_outlet TEXT NOT NULL,
    channel TEXT NOT NULL CHECK (channel IN ('WHATSAPP', 'EMAIL')),
    recipient TEXT NOT NULL,
    member_id UUID REFERENCES public.web_members(id) ON DELETE SET NULL,
    booking_id UUID,
    status TEXT NOT NULL CHECK (status IN ('SENT', 'SKIPPED', 'FAILED')),
    provider TEXT NOT NULL DEFAULT 'FONNTE',
    provider_response JSONB,
    error_message TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_web_digital_bill_logs_sent_once
    ON public.web_digital_bill_logs (id_payment, channel)
    WHERE status = 'SENT';

CREATE INDEX IF NOT EXISTS idx_web_digital_bill_logs_outlet_created
    ON public.web_digital_bill_logs (kode_outlet, created_at DESC);

ALTER TABLE public.web_digital_bill_logs ENABLE ROW LEVEL SECURITY;

-- 2. RPC: Lookup web_members from ZenSystem POS (edScan or trans_master.notes)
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
    v_booking RECORD;
    v_booking_wa TEXT := NULL;
    v_member RECORD;
BEGIN
    -- A. Direct query matching (member_code, UUID, email, or normalized WA)
    IF v_query IS NOT NULL THEN
        IF v_query ~* '^ZM-[A-Za-z0-9]+$' THEN
            SELECT
                m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                COALESCE(m.phone_otentication, false) AS phone_otentication,
                COALESCE(m.send_bill_wa, true) AS send_bill_wa,
                COALESCE(m.send_bill_email, true) AS send_bill_email,
                COALESCE(m.loyalty_points, 0) AS loyalty_points
            INTO v_member
            FROM public.web_members m
            WHERE m.active = true
              AND UPPER(TRIM(m.member_code)) = UPPER(v_query)
            LIMIT 1;
        ELSIF v_query ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
            SELECT
                m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                COALESCE(m.phone_otentication, false) AS phone_otentication,
                COALESCE(m.send_bill_wa, true) AS send_bill_wa,
                COALESCE(m.send_bill_email, true) AS send_bill_email,
                COALESCE(m.loyalty_points, 0) AS loyalty_points
            INTO v_member
            FROM public.web_members m
            WHERE m.active = true
              AND m.id = v_query::uuid
            LIMIT 1;
        ELSIF POSITION('@' IN v_query) > 1 THEN
            SELECT
                m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                COALESCE(m.phone_otentication, false) AS phone_otentication,
                COALESCE(m.send_bill_wa, true) AS send_bill_wa,
                COALESCE(m.send_bill_email, true) AS send_bill_email,
                COALESCE(m.loyalty_points, 0) AS loyalty_points
            INTO v_member
            FROM public.web_members m
            WHERE m.active = true
              AND LOWER(TRIM(m.email)) = LOWER(v_query)
            ORDER BY m.update_at DESC
            LIMIT 1;
        ELSE
            v_norm_wa := public.normalize_valid_pos_whatsapp(v_query);
            IF v_norm_wa IS NOT NULL THEN
                SELECT
                    m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                    COALESCE(m.phone_otentication, false) AS phone_otentication,
                    COALESCE(m.send_bill_wa, true) AS send_bill_wa,
                    COALESCE(m.send_bill_email, true) AS send_bill_email,
                    COALESCE(m.loyalty_points, 0) AS loyalty_points
                INTO v_member
                FROM public.web_members m
                WHERE m.active = true
                  AND public.normalize_valid_pos_whatsapp(m.phone_wa) = v_norm_wa
                ORDER BY COALESCE(m.phone_otentication, false) DESC, m.update_at DESC
                LIMIT 1;
            END IF;
        END IF;
    END IF;

    -- B. Fallback via booking_id if member not matched yet
    IF v_member.id IS NULL AND p_booking_id IS NOT NULL THEN
        SELECT b.contact_member_id, b.contact_phone_wa
        INTO v_booking
        FROM public.web_bookings b
        WHERE b.id = p_booking_id
        LIMIT 1;

        IF FOUND THEN
            v_booking_wa := public.normalize_valid_pos_whatsapp(v_booking.contact_phone_wa);
            v_norm_wa := COALESCE(v_norm_wa, v_booking_wa);

            IF v_booking.contact_member_id IS NOT NULL THEN
                SELECT
                    m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                    COALESCE(m.phone_otentication, false) AS phone_otentication,
                    COALESCE(m.send_bill_wa, true) AS send_bill_wa,
                    COALESCE(m.send_bill_email, true) AS send_bill_email,
                    COALESCE(m.loyalty_points, 0) AS loyalty_points
                INTO v_member
                FROM public.web_members m
                WHERE m.active = true
                  AND m.id = v_booking.contact_member_id
                LIMIT 1;
            END IF;

            IF v_member.id IS NULL AND v_booking_wa IS NOT NULL THEN
                SELECT
                    m.id, m.member_code, m.full_name, m.phone_wa, m.email,
                    COALESCE(m.phone_otentication, false) AS phone_otentication,
                    COALESCE(m.send_bill_wa, true) AS send_bill_wa,
                    COALESCE(m.send_bill_email, true) AS send_bill_email,
                    COALESCE(m.loyalty_points, 0) AS loyalty_points
                INTO v_member
                FROM public.web_members m
                WHERE m.active = true
                  AND public.normalize_valid_pos_whatsapp(m.phone_wa) = v_booking_wa
                ORDER BY COALESCE(m.phone_otentication, false) DESC, m.update_at DESC
                LIMIT 1;
            END IF;
        END IF;
    END IF;

    IF v_member.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'found', true,
            'member_id', v_member.id,
            'member_code', COALESCE(v_member.member_code, ''),
            'full_name', COALESCE(v_member.full_name, ''),
            'phone_wa', COALESCE(v_member.phone_wa, ''),
            'email', COALESCE(v_member.email, ''),
            'phone_otentication', COALESCE(v_member.phone_otentication, false),
            'send_bill_wa', COALESCE(v_member.send_bill_wa, true),
            'send_bill_email', COALESCE(v_member.send_bill_email, true),
            'loyalty_points', COALESCE(v_member.loyalty_points, 0),
            'normalized_wa', COALESCE(public.normalize_valid_pos_whatsapp(v_member.phone_wa), v_norm_wa, '')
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

-- 3. RPC: Mark booking as COMPLETED when payment finishes in ZenSystem POS
CREATE OR REPLACE FUNCTION public.mark_desktop_booking_completed(
    p_booking_id UUID,
    p_kode_outlet TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_updated RECORD;
    v_existing_status TEXT;
BEGIN
    IF p_booking_id IS NULL OR v_outlet IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Parameter booking_id dan kode_outlet wajib diisi.'
        );
    END IF;

    UPDATE public.web_bookings
    SET
        status = 'COMPLETED',
        updated_at = now()
    WHERE id = p_booking_id
      AND kode_outlet = v_outlet
      AND status IN ('CHECKED_IN', 'CONFIRMED', 'PENDING_APPROVAL')
    RETURNING id, booking_number, status
    INTO v_updated;

    IF FOUND THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_completed', false,
            'id', v_updated.id,
            'booking_number', v_updated.booking_number,
            'status', v_updated.status
        );
    END IF;

    SELECT b.status
    INTO v_existing_status
    FROM public.web_bookings b
    WHERE b.id = p_booking_id
      AND b.kode_outlet = v_outlet;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Data booking tidak ditemukan untuk outlet ini.'
        );
    END IF;

    IF v_existing_status = 'COMPLETED' THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_completed', true,
            'status', 'COMPLETED'
        );
    END IF;

    RETURN jsonb_build_object(
        'success', false,
        'error', format('Status booking tidak dapat diselesaikan (%s).', v_existing_status)
    );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_desktop_booking_completed(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_desktop_booking_completed(UUID, TEXT) TO anon, authenticated, service_role;
