-- ==============================================================================
-- Migration: Desktop Load Booking RPCs (FPosLoadBooking.pas)
-- Date: 2026-12-06
-- Description:
--   1. Creates `public.get_desktop_bookings_for_load(p_kode_outlet, p_booking_date)`
--      returning CONFIRMED & PENDING_APPROVAL bookings for the outlet on the
--      target WIB date (excluding CHECKED_IN, COMPLETED, CANCELLED, NO_SHOW),
--      along with nested guest details from `public.web_booking_guests`.
--   2. Creates `public.mark_desktop_booking_checked_in(p_booking_id, p_kode_outlet)`
--      to atomically transition a booking to `CHECKED_IN` with outlet validation
--      and double check-in protection.
-- ==============================================================================

-- 1. RPC: Fetch CONFIRMED & PENDING_APPROVAL bookings with guest details for ZenSystem Desktop
CREATE OR REPLACE FUNCTION public.get_desktop_bookings_for_load(
    p_kode_outlet TEXT,
    p_booking_date DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_target_date DATE := COALESCE(p_booking_date, (now() AT TIME ZONE 'Asia/Jakarta')::date);
    v_rows JSONB := '[]'::jsonb;
BEGIN
    IF v_outlet IS NULL THEN
        RETURN '[]'::jsonb;
    END IF;

    WITH active_bookings AS (
        SELECT
            b.id,
            b.booking_number,
            b.kode_outlet,
            b.booking_date,
            b.booking_time,
            b.contact_name,
            b.contact_phone_wa,
            b.guest_count,
            b.status,
            b.source,
            b.notes,
            b.created_at
        FROM public.web_bookings b
        WHERE b.kode_outlet = v_outlet
          AND b.booking_date = v_target_date
          AND b.status IN ('CONFIRMED', 'PENDING_APPROVAL')
    ),
    guests_agg AS (
        SELECT
            g.booking_id,
            jsonb_agg(
                jsonb_build_object(
                    'id', g.id,
                    'guest_order', g.guest_order,
                    'guest_name', g.guest_name,
                    'guest_phone_wa', g.guest_phone_wa,
                    'guest_gender', g.guest_gender,
                    'service_type', g.service_type,
                    'therapist_kodekaryawan', g.therapist_kodekaryawan,
                    'therapist_idkaryawan', g.therapist_idkaryawan,
                    'therapist_name', g.therapist_name,
                    'guest_notes', g.guest_notes
                )
                ORDER BY g.guest_order ASC, g.created_at ASC
            ) AS guests_json,
            COUNT(*)::int AS cnt_guests
        FROM public.web_booking_guests g
        JOIN active_bookings ab ON ab.id = g.booking_id
        GROUP BY g.booking_id
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', ab.id,
                'booking_number', ab.booking_number,
                'kode_outlet', ab.kode_outlet,
                'booking_date', ab.booking_date::text,
                'booking_time', to_char(ab.booking_time, 'HH24:MI'),
                'contact_name', ab.contact_name,
                'contact_phone_wa', ab.contact_phone_wa,
                'guest_count', COALESCE(ga.cnt_guests, ab.guest_count),
                'status', ab.status,
                'source', ab.source,
                'notes', ab.notes,
                'guests', COALESCE(ga.guests_json, '[]'::jsonb)
            )
            ORDER BY ab.booking_time ASC, ab.created_at ASC
        ),
        '[]'::jsonb
    )
    INTO v_rows
    FROM active_bookings ab
    LEFT JOIN guests_agg ga ON ga.booking_id = ab.id;

    RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.get_desktop_bookings_for_load(TEXT, DATE) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_desktop_bookings_for_load(TEXT, DATE) TO anon, authenticated, service_role;

-- 2. RPC: Atomically mark booking as CHECKED_IN from ZenSystem Desktop
CREATE OR REPLACE FUNCTION public.mark_desktop_booking_checked_in(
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
        status = 'CHECKED_IN',
        updated_at = now()
    WHERE id = p_booking_id
      AND kode_outlet = v_outlet
      AND status IN ('CONFIRMED', 'PENDING_APPROVAL')
    RETURNING id, booking_number, status
    INTO v_updated;

    IF FOUND THEN
        RETURN jsonb_build_object(
            'success', true,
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

    IF v_existing_status = 'CHECKED_IN' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Booking sudah berstatus CHECKED_IN.'
        );
    END IF;

    RETURN jsonb_build_object(
        'success', false,
        'error', format('Status booking tidak valid (%s).', v_existing_status)
    );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_desktop_booking_checked_in(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_desktop_booking_checked_in(UUID, TEXT) TO anon, authenticated, service_role;
