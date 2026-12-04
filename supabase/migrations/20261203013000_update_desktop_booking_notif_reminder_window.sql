-- ==============================================================================
-- Migration: Update Desktop Booking Notification RPC to Reminder Window (Opsi A)
-- Date: 2026-12-03
-- Description:
--   Restricts `public.get_desktop_booking_notifications` to only return
--   bookings whose arrival timestamp `(booking_date + booking_time)` falls
--   within `[now_local - p_grace_minutes, now_local + p_lead_minutes]`
--   (default: 30 minutes before arrival until +15 minutes after arrival) in
--   the branch's local Indonesian timezone (WIB / WITA), while status is still
--   PENDING_APPROVAL or CONFIRMED.
-- ==============================================================================

DROP FUNCTION IF EXISTS public.get_desktop_booking_notifications(TEXT);
DROP FUNCTION IF EXISTS public.get_desktop_booking_notifications(TEXT, INTEGER, INTEGER);

CREATE OR REPLACE FUNCTION public.get_desktop_booking_notifications(
    p_kode_outlet TEXT,
    p_lead_minutes INTEGER DEFAULT 30,
    p_grace_minutes INTEGER DEFAULT 15
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_lead INTEGER := LEAST(GREATEST(COALESCE(p_lead_minutes, 30), 5), 240);
    v_grace INTEGER := LEAST(GREATEST(COALESCE(p_grace_minutes, 15), 0), 120);
    v_province TEXT;
    v_tz TEXT := 'Asia/Jakarta';
    v_now_local TIMESTAMP;
    v_rows JSONB := '[]'::jsonb;
BEGIN
    IF v_outlet IS NULL THEN
        RETURN '[]'::jsonb;
    END IF;

    SELECT UPPER(TRIM(COALESCE(mo.province, '')))
    INTO v_province
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_outlet;

    IF v_outlet IN ('107', '110', '115')
       OR v_province LIKE '%BALI%'
       OR v_province LIKE '%SULAWESI%'
       OR v_province LIKE '%NTB%'
       OR v_province LIKE '%NTT%'
       OR v_province LIKE '%NUSA TENGGARA%'
       OR v_province LIKE '%KALIMANTAN TIMUR%'
       OR v_province LIKE '%KALIMANTAN SELATAN%'
       OR v_province LIKE '%KALIMANTAN UTARA%' THEN
        v_tz := 'Asia/Makassar';
    END IF;

    v_now_local := (now() AT TIME ZONE v_tz);

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_rows
    FROM (
        SELECT jsonb_build_object(
            'id', b.id,
            'booking_number', b.booking_number,
            'booking_date', b.booking_date::text,
            'booking_time', to_char(b.booking_time, 'HH24:MI'),
            'contact_name', b.contact_name,
            'guest_count', b.guest_count,
            'status', b.status,
            'source', b.source,
            'minutes_until', ROUND(EXTRACT(EPOCH FROM ((b.booking_date + b.booking_time) - v_now_local)) / 60.0)::int,
            'created_at', b.created_at,
            'updated_at', b.updated_at
        ) AS row_obj
        FROM public.web_bookings b
        WHERE b.kode_outlet = v_outlet
          AND b.status IN ('PENDING_APPROVAL', 'CONFIRMED')
          AND v_now_local >= ((b.booking_date + b.booking_time) - make_interval(mins => v_lead))
          AND v_now_local <= ((b.booking_date + b.booking_time) + make_interval(mins => v_grace))
        ORDER BY b.booking_date ASC, b.booking_time ASC, b.created_at ASC
        LIMIT 50
    ) sub;

    RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.get_desktop_booking_notifications(TEXT, INTEGER, INTEGER) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_desktop_booking_notifications(TEXT, INTEGER, INTEGER) TO anon, authenticated, service_role;
