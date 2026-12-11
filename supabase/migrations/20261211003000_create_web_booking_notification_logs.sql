-- ==============================================================================
-- Migration: Create web_booking_notification_logs & enrich booking RPCs
-- Date: 2026-12-11
-- Description:
--   1. Creates `public.web_booking_notification_logs` (isolated `web_*****` table)
--      to audit automated WhatsApp (Fonnte) and Email (n8n Webhook -> Gmail)
--      booking confirmation dispatches & manual resends.
--   2. Enables strict RLS (service_role only for table access).
--   3. Enriches `get_pos_bookings`, `get_pos_booking_requests`, and
--      `get_booking_request_by_chat_room` with latest per-channel notification
--      statuses (`notif_wa_*` and `notif_email_*`).
-- ==============================================================================

-- 1. Notification Audit Log Table
CREATE TABLE IF NOT EXISTS public.web_booking_notification_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.web_bookings(id) ON DELETE CASCADE,
    request_id UUID REFERENCES public.web_booking_requests(id) ON DELETE SET NULL,
    kode_outlet TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet),
    channel TEXT NOT NULL CHECK (channel IN ('WHATSAPP', 'EMAIL')),
    recipient TEXT,
    status TEXT NOT NULL CHECK (status IN ('SENT', 'FAILED', 'SKIPPED')),
    provider TEXT NOT NULL,
    error_message TEXT,
    provider_response JSONB,
    triggered_by UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    is_resend BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    sent_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_web_booking_notif_logs_booking_channel_created
    ON public.web_booking_notification_logs (booking_id, channel, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_web_booking_notif_logs_outlet_created
    ON public.web_booking_notification_logs (kode_outlet, created_at DESC);

-- Strict RLS & Grants (all client mutations & reads go via Edge Function / SECURITY DEFINER RPC)
ALTER TABLE public.web_booking_notification_logs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.web_booking_notification_logs FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.web_booking_notification_logs TO service_role;

-- 2. Enrich RPC: get_pos_bookings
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

    SELECT mo.name_outlet
    INTO v_name_outlet
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_target_outlet;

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
            em_log.sent_at AS notif_email_sent_at
        FROM public.web_bookings b
        LEFT JOIN public.web_members cm ON cm.id = b.contact_member_id
        LEFT JOIN public.users_profile up ON up.uid = b.created_by
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = b.id
              AND l.channel = 'WHATSAPP'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) wa_log ON true
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = b.id
              AND l.channel = 'EMAIL'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) em_log ON true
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

-- 3. Enrich RPC: get_pos_booking_requests
CREATE OR REPLACE FUNCTION public.get_pos_booking_requests(
    p_kode_outlet TEXT DEFAULT NULL,
    p_status TEXT DEFAULT 'ACTIVE',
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
    v_status_filter TEXT := UPPER(TRIM(COALESCE(p_status, 'ACTIVE')));
    v_search TEXT := NULLIF(TRIM(COALESCE(p_search, '')), '');

    v_requests JSONB := '[]'::jsonb;
    v_pending_count INTEGER := 0;
    v_discussion_count INTEGER := 0;
    v_approved_count INTEGER := 0;
    v_rejected_count INTEGER := 0;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 18, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang melihat permintaan booking online.' USING ERRCODE = '42501';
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

    SELECT mo.name_outlet
    INTO v_name_outlet
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_target_outlet;

    SELECT
        COUNT(*) FILTER (WHERE r.status = 'PENDING_CONFIRMATION')::int,
        COUNT(*) FILTER (WHERE r.status = 'IN_DISCUSSION')::int,
        COUNT(*) FILTER (WHERE r.status = 'APPROVED')::int,
        COUNT(*) FILTER (WHERE r.status IN ('REJECTED', 'CANCELLED_BY_MEMBER'))::int
    INTO
        v_pending_count,
        v_discussion_count,
        v_approved_count,
        v_rejected_count
    FROM public.web_booking_requests r
    WHERE r.kode_outlet = v_target_outlet;

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_requests
    FROM (
        SELECT jsonb_build_object(
            'id', r.id,
            'request_number', r.request_number,
            'kode_outlet', r.kode_outlet,
            'name_outlet', COALESCE(v_name_outlet, r.kode_outlet),
            'member_id', r.member_id,
            'member_code', m.member_code,
            'member_verified', COALESCE(m.phone_otentication, false),
            'contact_name', r.contact_name,
            'contact_phone_wa', r.contact_phone_wa,
            'requested_date', r.requested_date::text,
            'requested_time', to_char(r.requested_time, 'HH24:MI'),
            'guest_count', r.guest_count,
            'guests_payload', COALESCE(r.guests_payload, '[]'::jsonb),
            'wellness_snapshot', COALESCE(r.wellness_snapshot, '{}'::jsonb),
            'notes', r.notes,
            'chat_room_id', r.chat_room_id,
            'chat_status', cr.status,
            'chat_unread_by_outlet', COALESCE(cr.unread_by_outlet, false),
            'chat_last_message', cr.last_message,
            'chat_last_message_at', cr.last_message_at,
            'status', r.status,
            'posted_booking_id', r.posted_booking_id,
            'posted_booking_number', r.posted_booking_number,
            'reviewed_by', r.reviewed_by,
            'reviewed_by_name', COALESCE(NULLIF(TRIM(up.full_name), ''), up.email),
            'reviewed_at', r.reviewed_at,
            'rejection_reason', r.rejection_reason,
            'notif_wa_status', wa_log.status,
            'notif_wa_error', wa_log.error_message,
            'notif_wa_sent_at', wa_log.sent_at,
            'notif_email_status', em_log.status,
            'notif_email_error', em_log.error_message,
            'notif_email_sent_at', em_log.sent_at,
            'created_at', r.created_at,
            'updated_at', r.updated_at
        ) AS row_obj
        FROM public.web_booking_requests r
        LEFT JOIN public.web_members m ON m.id = r.member_id
        LEFT JOIN public.web_chat_rooms cr ON cr.id = r.chat_room_id
        LEFT JOIN public.users_profile up ON up.uid = r.reviewed_by
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = r.posted_booking_id
              AND l.channel = 'WHATSAPP'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) wa_log ON true
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = r.posted_booking_id
              AND l.channel = 'EMAIL'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) em_log ON true
        WHERE r.kode_outlet = v_target_outlet
          AND (
              v_status_filter = 'ALL'
              OR (v_status_filter = 'ACTIVE' AND r.status IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION'))
              OR r.status = v_status_filter
          )
          AND (
              v_search IS NULL
              OR r.request_number ILIKE '%' || v_search || '%'
              OR r.contact_name ILIKE '%' || v_search || '%'
              OR COALESCE(r.contact_phone_wa, '') ILIKE '%' || v_search || '%'
              OR COALESCE(m.member_code, '') ILIKE '%' || v_search || '%'
              OR COALESCE(r.posted_booking_number, '') ILIKE '%' || v_search || '%'
          )
        ORDER BY
            CASE
                WHEN r.status = 'PENDING_CONFIRMATION' THEN 0
                WHEN r.status = 'IN_DISCUSSION' THEN 1
                ELSE 2
            END,
            r.created_at DESC
        LIMIT 100
    ) sub;

    RETURN jsonb_build_object(
        'kode_outlet', v_target_outlet,
        'name_outlet', COALESCE(v_name_outlet, v_target_outlet),
        'is_outlet_locked', v_is_locked,
        'can_manage_request', (v_user_role = 19),
        'summary', jsonb_build_object(
            'active_count', COALESCE(v_pending_count, 0) + COALESCE(v_discussion_count, 0),
            'pending_count', COALESCE(v_pending_count, 0),
            'discussion_count', COALESCE(v_discussion_count, 0),
            'approved_count', COALESCE(v_approved_count, 0),
            'rejected_count', COALESCE(v_rejected_count, 0)
        ),
        'requests', v_requests
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_booking_requests(TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pos_booking_requests(TEXT, TEXT, TEXT) TO authenticated, service_role;

-- 4. Enrich RPC: get_booking_request_by_chat_room
CREATE OR REPLACE FUNCTION public.get_booking_request_by_chat_room(p_room_id UUID)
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
    v_req JSONB := NULL;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 18, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak.' USING ERRCODE = '42501';
    END IF;

    v_is_locked := v_user_role IN (6, 11, 14, 15, 19);

    IF p_room_id IS NOT NULL THEN
        SELECT jsonb_build_object(
            'id', r.id,
            'request_number', r.request_number,
            'kode_outlet', r.kode_outlet,
            'name_outlet', COALESCE(mo.name_outlet, r.kode_outlet),
            'member_id', r.member_id,
            'member_code', m.member_code,
            'member_verified', COALESCE(m.phone_otentication, false),
            'contact_name', r.contact_name,
            'contact_phone_wa', r.contact_phone_wa,
            'requested_date', r.requested_date::text,
            'requested_time', to_char(r.requested_time, 'HH24:MI'),
            'guest_count', r.guest_count,
            'guests_payload', COALESCE(r.guests_payload, '[]'::jsonb),
            'wellness_snapshot', COALESCE(r.wellness_snapshot, '{}'::jsonb),
            'notes', r.notes,
            'chat_room_id', r.chat_room_id,
            'chat_status', cr.status,
            'chat_unread_by_outlet', COALESCE(cr.unread_by_outlet, false),
            'chat_last_message', cr.last_message,
            'chat_last_message_at', cr.last_message_at,
            'status', r.status,
            'posted_booking_id', r.posted_booking_id,
            'posted_booking_number', r.posted_booking_number,
            'reviewed_by', r.reviewed_by,
            'reviewed_by_name', COALESCE(NULLIF(TRIM(up.full_name), ''), up.email),
            'reviewed_at', r.reviewed_at,
            'rejection_reason', r.rejection_reason,
            'notif_wa_status', wa_log.status,
            'notif_wa_error', wa_log.error_message,
            'notif_wa_sent_at', wa_log.sent_at,
            'notif_email_status', em_log.status,
            'notif_email_error', em_log.error_message,
            'notif_email_sent_at', em_log.sent_at,
            'created_at', r.created_at,
            'updated_at', r.updated_at
        )
        INTO v_req
        FROM public.web_booking_requests r
        LEFT JOIN public.master_outlet mo ON mo.kode_outlet = r.kode_outlet
        LEFT JOIN public.web_members m ON m.id = r.member_id
        LEFT JOIN public.web_chat_rooms cr ON cr.id = r.chat_room_id
        LEFT JOIN public.users_profile up ON up.uid = r.reviewed_by
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = r.posted_booking_id
              AND l.channel = 'WHATSAPP'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) wa_log ON true
        LEFT JOIN LATERAL (
            SELECT l.status, l.error_message, l.sent_at
            FROM public.web_booking_notification_logs l
            WHERE l.booking_id = r.posted_booking_id
              AND l.channel = 'EMAIL'
            ORDER BY l.created_at DESC
            LIMIT 1
        ) em_log ON true
        WHERE r.chat_room_id = p_room_id
          AND (NOT v_is_locked OR r.kode_outlet = v_user_outlet)
        ORDER BY r.created_at DESC
        LIMIT 1;
    END IF;

    RETURN jsonb_build_object(
        'can_manage_request', (v_user_role = 19),
        'request', v_req
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_booking_request_by_chat_room(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_booking_request_by_chat_room(UUID) TO authenticated, service_role;
