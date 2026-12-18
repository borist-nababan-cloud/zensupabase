-- ==============================================================================
-- Migration: Add WhatsApp Booking Cancellation Notification Support
-- Date: 2026-12-18
-- Description:
--   1. Extends `web_booking_notification_logs.notification_type` check
--      constraint to allow `'CANCELLATION'` alongside `'CONFIRMATION'` and
--      `'REMINDER'`.
--   2. Updates `public.get_pos_bookings` to expose latest WhatsApp
--      cancellation dispatch audit fields per booking (`notif_cancel_wa_*`).
-- ==============================================================================

ALTER TABLE public.web_booking_notification_logs
    DROP CONSTRAINT IF EXISTS web_booking_notification_logs_notification_type_check;

ALTER TABLE public.web_booking_notification_logs
    ADD CONSTRAINT web_booking_notification_logs_notification_type_check
    CHECK (notification_type IN ('CONFIRMATION', 'REMINDER', 'CANCELLATION'));

CREATE OR REPLACE FUNCTION public.get_pos_bookings(
    p_kode_outlet TEXT DEFAULT NULL,
    p_booking_date DATE DEFAULT NULL,
    p_status TEXT DEFAULT NULL,
    p_search TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_user_role INTEGER;
    v_user_outlet TEXT;
    v_is_locked BOOLEAN := false;
    v_target_outlet TEXT;
    v_name_outlet TEXT;
    v_outlet_address TEXT;
    v_outlet_city TEXT;
    v_outlet_province TEXT;
    v_outlet_contact TEXT;
    v_outlet_wa_status TEXT;
    v_outlet_wa_phone TEXT;
    v_today_wib DATE := (now() AT TIME ZONE 'Asia/Jakarta')::date;
    v_target_date DATE;
    v_status_filter TEXT := NULLIF(UPPER(TRIM(COALESCE(p_status, ''))), '');
    v_search TEXT := NULLIF(TRIM(COALESCE(p_search, '')), '');

    v_bookings JSONB := '[]'::jsonb;
    v_total_bookings INTEGER := 0;
    v_total_guests INTEGER := 0;
    v_rf_guests INTEGER := 0;
    v_bm_guests INTEGER := 0;
    v_unassigned_guests INTEGER := 0;
    v_confirmed_count INTEGER := 0;
    v_checked_in_count INTEGER := 0;
    v_pending_count INTEGER := 0;
    v_cancelled_count INTEGER := 0;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang membuka menu Booking.' USING ERRCODE = '42501';
    END IF;

    v_is_locked := v_user_role IN (6, 11, 14, 15, 19);

    IF v_is_locked THEN
        IF v_user_outlet IS NULL THEN
            RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil pengguna Anda.' USING ERRCODE = '22023';
        END IF;
        v_target_outlet := v_user_outlet;
    ELSE
        IF UPPER(TRIM(COALESCE(p_kode_outlet, ''))) = 'ALL' THEN
            RAISE EXCEPTION 'Pilih 1 outlet spesifik (opsi Semua Outlet tidak diizinkan).' USING ERRCODE = '22023';
        END IF;
        v_target_outlet := COALESCE(NULLIF(TRIM(p_kode_outlet), ''), '101');
    END IF;

    v_target_date := COALESCE(p_booking_date, v_today_wib);

    SELECT
        mo.name_outlet,
        NULLIF(TRIM(CONCAT_WS(', ', NULLIF(TRIM(mo.alamat), ''), NULLIF(TRIM(mo.city), ''))), ''),
        NULLIF(TRIM(mo.city), ''),
        NULLIF(TRIM(mo.province), ''),
        NULLIF(TRIM(CONCAT_WS(' / ',
            CASE WHEN NULLIF(TRIM(mo.no_wa), '') IS NOT NULL THEN 'WA ' || TRIM(mo.no_wa) END,
            CASE WHEN NULLIF(TRIM(mo.no_telp), '') IS NOT NULL THEN 'Telp ' || TRIM(mo.no_telp) END
        )), '')
    INTO
        v_name_outlet,
        v_outlet_address,
        v_outlet_city,
        v_outlet_province,
        v_outlet_contact
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_target_outlet;

    SELECT
        s.status,
        s.wa_phone
    INTO
        v_outlet_wa_status,
        v_outlet_wa_phone
    FROM public.crm_wa_sessions s
    WHERE s.kode_outlet = v_target_outlet;

    WITH filtered_bookings AS (
        SELECT
            b.*,
            cm.member_code AS contact_member_code,
            cm.phone_otentication AS contact_member_verified,
            cm.wellness_notes AS contact_wellness_notes,
            COALESCE(NULLIF(TRIM(up.full_name), ''), up.email) AS created_by_name,
            wa_log.status AS notif_wa_status,
            wa_log.error_message AS notif_wa_error,
            wa_log.sent_at AS notif_wa_sent_at,
            em_log.status AS notif_email_status,
            em_log.error_message AS notif_email_error,
            em_log.sent_at AS notif_email_sent_at,
            COALESCE(rem_log.notif_reminder_wa_count, 0) AS notif_reminder_wa_count,
            rem_log.notif_reminder_wa_last_sent_at,
            rem_log.notif_reminder_wa_last_status,
            rem_log.notif_reminder_wa_last_error,
            cancel_log.status AS notif_cancel_wa_status,
            cancel_log.error_message AS notif_cancel_wa_error,
            cancel_log.sent_at AS notif_cancel_wa_sent_at
        FROM public.web_bookings b
        LEFT JOIN public.web_members cm ON cm.id = b.contact_member_id
        LEFT JOIN public.users_profile up ON up.uid = b.created_by
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = b.id
              AND l.notification_type = 'CONFIRMATION'
              AND l.channel = 'WHATSAPP'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) wa_log ON true
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = b.id
              AND l.notification_type = 'CONFIRMATION'
              AND l.channel = 'EMAIL'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) em_log ON true
        LEFT JOIN LATERAL (
            SELECT
                COUNT(*) FILTER (WHERE l.status = 'SENT')::int AS notif_reminder_wa_count,
                MAX(l.sent_at) FILTER (WHERE l.status = 'SENT') AS notif_reminder_wa_last_sent_at,
                (ARRAY_AGG(l.status ORDER BY l.created_at DESC))[1] AS notif_reminder_wa_last_status,
                (ARRAY_AGG(l.error_message ORDER BY l.created_at DESC))[1] AS notif_reminder_wa_last_error
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = b.id
              AND l.notification_type = 'REMINDER'
              AND l.channel = 'WHATSAPP'
        ) rem_log ON true
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = b.id
              AND l.notification_type = 'CANCELLATION'
              AND l.channel = 'WHATSAPP'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) cancel_log ON true
        WHERE b.kode_outlet = v_target_outlet
          AND b.booking_date = v_target_date
          AND (
              v_status_filter IS NULL
              OR v_status_filter = 'ALL'
              OR b.status = v_status_filter
          )
          AND (
              v_search IS NULL
              OR b.booking_number ILIKE '%' || v_search || '%'
              OR b.contact_name ILIKE '%' || v_search || '%'
              OR COALESCE(b.contact_phone_wa, '') ILIKE '%' || v_search || '%'
              OR EXISTS (
                  SELECT 1
                  FROM public.web_booking_guests bg_s
                  WHERE bg_s.booking_id = b.id
                    AND (
                        bg_s.guest_name ILIKE '%' || v_search || '%'
                        OR COALESCE(bg_s.guest_phone_wa, '') ILIKE '%' || v_search || '%'
                        OR COALESCE(bg_s.therapist_name, '') ILIKE '%' || v_search || '%'
                        OR COALESCE(bg_s.therapist_idkaryawan, '') ILIKE '%' || v_search || '%'
                    )
              )
          )
    ),
    guests_agg AS (
        SELECT
            g.booking_id,
            jsonb_agg(
                jsonb_build_object(
                    'id', g.id,
                    'booking_id', g.booking_id,
                    'guest_order', g.guest_order,
                    'guest_name', g.guest_name,
                    'guest_phone_wa', g.guest_phone_wa,
                    'guest_gender', g.guest_gender,
                    'member_id', g.member_id,
                    'member_code', gm.member_code,
                    'member_verified', COALESCE(gm.phone_otentication, false),
                    'wellness_notes', COALESCE(gm.wellness_notes, '{}'::jsonb),
                    'service_type', g.service_type,
                    'therapist_kodekaryawan', g.therapist_kodekaryawan,
                    'therapist_idkaryawan', g.therapist_idkaryawan,
                    'therapist_name', g.therapist_name,
                    'guest_notes', g.guest_notes
                )
                ORDER BY g.guest_order ASC, g.created_at ASC
            ) AS guests_json,
            COUNT(*)::int AS cnt_guests,
            COUNT(*) FILTER (WHERE g.service_type = 'RF')::int AS cnt_rf,
            COUNT(*) FILTER (WHERE g.service_type = 'BM')::int AS cnt_bm,
            COUNT(*) FILTER (WHERE g.therapist_kodekaryawan IS NULL)::int AS cnt_unassigned
        FROM public.web_booking_guests g
        JOIN filtered_bookings fb ON fb.id = g.booking_id
        LEFT JOIN public.web_members gm ON gm.id = g.member_id
        GROUP BY g.booking_id
    )
    SELECT
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'id', fb.id,
                    'booking_number', fb.booking_number,
                    'kode_outlet', fb.kode_outlet,
                    'booking_date', fb.booking_date::text,
                    'booking_time', to_char(fb.booking_time, 'HH24:MI'),
                    'contact_name', fb.contact_name,
                    'contact_phone_wa', fb.contact_phone_wa,
                    'contact_member_id', fb.contact_member_id,
                    'contact_member_code', fb.contact_member_code,
                    'contact_member_verified', COALESCE(fb.contact_member_verified, false),
                    'contact_wellness_notes', COALESCE(fb.contact_wellness_notes, '{}'::jsonb),
                    'guest_count', COALESCE(ga.cnt_guests, fb.guest_count),
                    'source', fb.source,
                    'status', fb.status,
                    'notes', fb.notes,
                    'created_by', fb.created_by,
                    'created_by_name', fb.created_by_name,
                    'created_at', fb.created_at,
                    'updated_at', fb.updated_at,
                    'notif_wa_status', fb.notif_wa_status,
                    'notif_wa_error', fb.notif_wa_error,
                    'notif_wa_sent_at', fb.notif_wa_sent_at,
                    'notif_email_status', fb.notif_email_status,
                    'notif_email_error', fb.notif_email_error,
                    'notif_email_sent_at', fb.notif_email_sent_at,
                    'notif_reminder_wa_count', COALESCE(fb.notif_reminder_wa_count, 0),
                    'notif_reminder_wa_last_sent_at', fb.notif_reminder_wa_last_sent_at,
                    'notif_reminder_wa_last_status', fb.notif_reminder_wa_last_status,
                    'notif_reminder_wa_last_error', fb.notif_reminder_wa_last_error,
                    'notif_cancel_wa_status', fb.notif_cancel_wa_status,
                    'notif_cancel_wa_error', fb.notif_cancel_wa_error,
                    'notif_cancel_wa_sent_at', fb.notif_cancel_wa_sent_at,
                    'guests', COALESCE(ga.guests_json, '[]'::jsonb)
                )
                ORDER BY fb.booking_time ASC, fb.created_at ASC
            ),
            '[]'::jsonb
        ),
        COUNT(*)::int,
        COALESCE(SUM(COALESCE(ga.cnt_guests, fb.guest_count)), 0)::int,
        COALESCE(SUM(COALESCE(ga.cnt_rf, 0)), 0)::int,
        COALESCE(SUM(COALESCE(ga.cnt_bm, 0)), 0)::int,
        COALESCE(SUM(COALESCE(ga.cnt_unassigned, 0)) FILTER (WHERE fb.status NOT IN ('CANCELLED', 'NO_SHOW', 'COMPLETED')), 0)::int,
        COUNT(*) FILTER (WHERE fb.status = 'CONFIRMED')::int,
        COUNT(*) FILTER (WHERE fb.status = 'CHECKED_IN')::int,
        COUNT(*) FILTER (WHERE fb.status = 'PENDING_APPROVAL')::int,
        COUNT(*) FILTER (WHERE fb.status IN ('CANCELLED', 'NO_SHOW'))::int
    INTO
        v_bookings,
        v_total_bookings,
        v_total_guests,
        v_rf_guests,
        v_bm_guests,
        v_unassigned_guests,
        v_confirmed_count,
        v_checked_in_count,
        v_pending_count,
        v_cancelled_count
    FROM filtered_bookings fb
    LEFT JOIN guests_agg ga ON ga.booking_id = fb.id;

    RETURN jsonb_build_object(
        'kode_outlet', v_target_outlet,
        'name_outlet', COALESCE(v_name_outlet, v_target_outlet),
        'booking_date', v_target_date::text,
        'today_wib', v_today_wib::text,
        'is_outlet_locked', v_is_locked,
        'can_manage_booking', (v_user_role = 19),
        'outlet_wa_connected', (COALESCE(v_outlet_wa_status, 'DISCONNECTED') = 'CONNECTED'),
        'outlet_wa_status', COALESCE(v_outlet_wa_status, 'DISCONNECTED'),
        'outlet_wa_phone', v_outlet_wa_phone,
        'outlet_address', v_outlet_address,
        'outlet_city', v_outlet_city,
        'outlet_province', v_outlet_province,
        'outlet_contact', v_outlet_contact,
        'summary', jsonb_build_object(
            'total_bookings', COALESCE(v_total_bookings, 0),
            'total_guests', COALESCE(v_total_guests, 0),
            'rf_guests', COALESCE(v_rf_guests, 0),
            'bm_guests', COALESCE(v_bm_guests, 0),
            'unassigned_guests', COALESCE(v_unassigned_guests, 0),
            'confirmed_count', COALESCE(v_confirmed_count, 0),
            'checked_in_count', COALESCE(v_checked_in_count, 0),
            'pending_count', COALESCE(v_pending_count, 0),
            'cancelled_count', COALESCE(v_cancelled_count, 0)
        ),
        'bookings', v_bookings
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_bookings(TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pos_bookings(TEXT, DATE, TEXT, TEXT) TO authenticated, service_role;
